import Foundation
import AppKit
import SwiftUI
import Darwin
import Testing
@testable import Filicon
import FiliconAppServices
import FiliconChannels
import FiliconDomain
import FiliconProviderKit
import FiliconPersistence
import FiliconVoice

private actor StartupOperationProbe {
    private(set) var calls = 0
    func run(failing: Bool = false) throws {
        calls += 1
        if failing { throw CocoaError(.fileWriteUnknown) }
    }
}

private actor StartupSendProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct StartupAttachmentProvider: AIProvider {
    let probe: StartupSendProbe
    let descriptor = ProviderDescriptor(id: "quota-document", displayName: "Document fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        [.init(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.responseStarted(id: UUID().uuidString))
                continuation.yield(.textDelta("Document received"))
                continuation.yield(.completed(.stop))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor StartupCatalogGate {
    private var armed = false
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func arm() { armed = true; entered = false }
    func pauseIfArmed() async {
        guard armed else { return }
        armed = false; entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private struct StartupGatedCatalogProvider: AIProvider {
    let probe: StartupSendProbe
    let gate: StartupCatalogGate
    let descriptor = ProviderDescriptor(id: "quota-document", displayName: "Document fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        await gate.pauseIfArmed()
        return [.init(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        StartupAttachmentProvider(probe: probe).stream(request)
    }
}

private actor StartupBlockingCatalogGate {
    private(set) var entered = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pause() async {
        guard !released else { return }
        entered += 1
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

/// Identifies the expired request separately from any legitimate refresh
/// scheduled by account restoration after bootstrap.
private actor StartupSequencedCatalogGate {
    private(set) var attempts = 0
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    func nextModel() async -> String {
        attempts += 1
        guard attempts == 1 else { return "document-model" }
        if !released { await withCheckedContinuation { firstWaiter = $0 } }
        return "expired-model"
    }
    func release() {
        released = true
        firstWaiter?.resume()
        firstWaiter = nil
    }
}

private struct StartupSequencedCatalogProvider: AIProvider {
    let gate: StartupSequencedCatalogGate
    let descriptor = ProviderDescriptor(id: "quota-document", displayName: "Document fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        let identifier = await gate.nextModel()
        return [.init(id: ModelID(rawValue: identifier), capabilities: .init(inputModalities: [.text, .document]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        StartupAttachmentProvider(probe: StartupSendProbe()).stream(request)
    }
}

private struct StartupBlockingCatalogProvider: AIProvider {
    let gate: StartupBlockingCatalogGate
    let descriptor = ProviderDescriptor(id: "quota-document", displayName: "Document fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        await gate.pause()
        return [.init(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        StartupAttachmentProvider(probe: StartupSendProbe()).stream(request)
    }
}

private struct StartupVoiceProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "voice-fixture", displayName: "Voice fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        [.init(id: "voice-model", capabilities: .init(inputModalities: [.text, .audio]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

@MainActor private final class StartupVoiceRecorder: VoiceRecordingDriver {
    let root: URL
    private(set) var currentURL: URL?
    init(root: URL) { self.root = root }
    func requestPermission() async -> Bool { true }
    func start(maximumDuration: TimeInterval) throws {
        let url = root.appending(path: "voice-\(UUID().uuidString).m4a")
        try Data("Recorded audio".utf8).write(to: url)
        currentURL = url
    }
    func currentDuration() -> TimeInterval { 2 }
    func currentLevel() -> Float { 0.5 }
    func stop() throws -> VoiceRecording {
        guard let currentURL else { throw VoiceComposerError.recordingUnavailable }
        return .init(fileURL: currentURL, duration: 2)
    }
    func cancel() {
        if let currentURL { try? FileManager.default.removeItem(at: currentURL) }
        currentURL = nil
    }
}

@MainActor private final class StartupVoiceTranscriber: VoiceTranscribing {
    func requestPermission() async -> Bool { true }
    func transcribe(fileURL: URL) async throws -> String { "Voice transcript" }
    func cancel() {}
}

private actor AttachmentScanOperationProbe {
    private(set) var started = false
    private(set) var finished = false
    func markStarted() { started = true }
    func markFinished() { finished = true }
}

private actor StartupQuotaScanGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pauseOnce() async {
        guard !entered else { return }
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private struct StartupCrashGateProvider: AIProvider {
    let gate: StartupQuotaScanGate
    let descriptor = ProviderDescriptor(id: "quota-document", displayName: "Document fixture", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] {
        [.init(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await gate.pauseOnce()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor StartupArmedDraftLoadGate {
    private var armed = false
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func arm() { armed = true; entered = false }
    func pauseIfArmed() async {
        guard armed else { return }
        armed = false; entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor StartupRetryGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class StartupQuotaFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: StorageQuotaFaultPoint?
    private var remaining = 0
    private var armCommitFailures = false
    func arm(_ point: StorageQuotaFaultPoint = .afterTemporaryWriteBeforeRename, times: Int = 1) {
        lock.lock(); defer { lock.unlock() }; armed = point; remaining = times
    }
    func failCommitAfterReservation(times: Int) {
        lock.lock(); defer { lock.unlock() }; armCommitFailures = true; remaining = times
    }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        lock.lock(); defer { lock.unlock() }
        if armCommitFailures, point == .afterReservationPersist {
            armCommitFailures = false
            armed = .afterTemporaryWriteBeforeRename
            return
        }
        if armed == point {
            remaining -= 1
            if remaining <= 0 { armed = nil }
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private final class StartupAttachmentFault: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var failurePoint: AttachmentLifecycleFaultPoint = .beforeCommitDatabase
    private var failuresRemaining = 0
    private var allowedBeforeFailure = 0
    func setFailing(_ value: Bool, at point: AttachmentLifecycleFaultPoint = .beforeCommitDatabase) {
        lock.lock(); defer { lock.unlock() }; failing = value; failurePoint = point; allowedBeforeFailure = 0
    }
    func failAfterSuccessfulCommits(_ count: Int, at point: AttachmentLifecycleFaultPoint) {
        lock.lock(); defer { lock.unlock() }
        failing = true; failurePoint = point; allowedBeforeFailure = count
    }
    func failNext() { lock.lock(); defer { lock.unlock() }; failuresRemaining = 1 }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        lock.lock(); defer { lock.unlock() }
        if failing && point == failurePoint && allowedBeforeFailure > 0 {
            allowedBeforeFailure -= 1
            return
        }
        if (failing && point == failurePoint) || (point == .beforeCommitDatabase && failuresRemaining > 0) {
            if point == .beforeCommitDatabase && failuresRemaining > 0 { failuresRemaining -= 1 }
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private final class StartupAttachmentImportGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        guard point == .afterUploadIndex else { return }
        entered.signal()
        guard resume.wait(timeout: .now() + 60) == .success else { throw CancellationError() }
    }
}

private actor StartupSecondImportGate {
    private(set) var waiting = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func checkpoint(_ url: URL) async {
        guard url.lastPathComponent == "second.txt", !released else { return }
        waiting = true
        await withCheckedContinuation { continuation = $0 }
        waiting = false
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

@Suite("Startup root, quota, and recovery app integration")
@MainActor
struct StartupRecoveryAppIntegrationTests {
    @Test func recreatedConversationCanBeLoadedEditedAndDeletedByTheApp() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let old = Conversation(title: "Old", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(old, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.delete(id: old.id)
        let fresh = Conversation(id: old.id, title: "Fresh", providerID: "fake", modelID: "fake-stream",
            messages: [.init(role: .user, text: "Fresh history")])
        _ = try await store.recreateDeletedConversation(fresh)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.selection == fresh.id)
        #expect(model.conversations.first(where: { $0.id == fresh.id })?.messages.map(\.text) == ["Fresh history"])
        let read = try #require(model.beginConversationRead(id: fresh.id, action: .unread))
        #expect(await model.recordConversationRead(read))
        #expect(try await store.unreadState(conversationID: fresh.id)?.isManuallyUnread == true)
        model.renameConversation(id: fresh.id, title: "Renamed")
        for _ in 0..<300 {
            if try await store.conversation(id: fresh.id)?.title == "Renamed" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.conversation(id: fresh.id)?.title == "Renamed")
        model.deleteConversation(id: fresh.id)
        for _ in 0..<300 {
            if try await store.conversation(id: fresh.id) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.conversation(id: fresh.id) == nil)
    }

    @Test func staleAppCannotEditOrDeleteRecreatedConversation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let old = Conversation(title: "Old", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(old, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try await store.delete(id: old.id)
        let fresh = Conversation(id: old.id, title: "Fresh", providerID: "fake", modelID: "fake-stream")
        _ = try await store.recreateDeletedConversation(fresh)
        model.renameConversation(id: old.id, title: "Stale edit")
        for _ in 0..<300 {
            if model.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.errorMessage != nil)
        #expect(try await store.conversation(id: old.id)?.title == "Fresh")
        model.errorMessage = nil
        model.deleteConversation(id: old.id)
        for _ in 0..<300 {
            if model.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.errorMessage != nil)
        #expect(try await store.conversation(id: old.id)?.title == "Fresh")
    }

    private func temporaryDirectory(_ name: String = UUID().uuidString) throws -> URL {
        // macOS exposes /var as a symlink; use the package's build directory so
        // these fixtures genuinely satisfy the production no-symlink policy.
        let value = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-startup-tests", directoryHint: .isDirectory)
            .appending(path: "filicon-startup-\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }

    @Test func workspaceStartupDoesNotWaitForModelCatalog() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Catalog wait", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupBlockingCatalogGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.registry.register(StartupBlockingCatalogProvider(gate: gate))
        let bootstrap = Task { await model.bootstrap() }
        for _ in 0..<300 {
            if await gate.entered > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered > 0)
        for _ in 0..<300 {
            if model.rootConnection.phase == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.rootConnection.phase == .connected)
        #expect(model.selection == conversation.id)
        #expect(model.isLoadingModels)
        #expect(model.selectedConversationConfigurationError != nil)
        await gate.release()
        await bootstrap.value
        for _ in 0..<300 {
            if !model.isLoadingModels { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isLoadingModels)
        #expect(model.selectedConversationConfigurationError == nil)
        #expect(model.availableModels.contains { $0.id == "document-model" })
    }

    @Test func blockedStartupCatalogCannotReplaceNewConversationModels() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Catalog wait", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupBlockingCatalogGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.registry.register(StartupBlockingCatalogProvider(gate: gate))
        let bootstrap = Task { await model.bootstrap() }
        for _ in 0..<300 {
            if await gate.entered > 0 && model.rootConnection.phase == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered > 0)
        #expect(model.rootConnection.phase == .connected)
        model.addConversation()
        for _ in 0..<300 {
            if model.selection != conversation.id && !model.isLoadingModels && model.selectedConversationConfigurationError == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let fresh = try #require(model.selectedConversation)
        #expect(fresh.id != conversation.id)
        #expect(fresh.providerID == "fake")
        #expect(model.selectedConversationConfigurationError == nil)
        await gate.release()
        await bootstrap.value
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.selection == fresh.id)
        #expect(model.selectedConversation?.providerID == "fake")
        #expect(model.selectedConversationConfigurationError == nil)
        #expect(!model.availableModels.contains { $0.id == "document-model" })
    }

    @Test func clearingSelectionEndsPendingModelLoading() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Catalog wait", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupBlockingCatalogGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.registry.register(StartupBlockingCatalogProvider(gate: gate))
        let bootstrap = Task { await model.bootstrap() }
        for _ in 0..<300 {
            if await gate.entered > 0 && model.rootConnection.phase == .connected { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered > 0)
        #expect(model.isLoadingModels)
        model.selection = nil
        await model.refreshModels()
        #expect(!model.isLoadingModels)
        #expect(model.availableModels.isEmpty)
        await gate.release()
        await bootstrap.value
    }

    @Test func catalogDeadlineReleasesCallerWhileProviderIsStillWaiting() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Catalog wait", providerID: "fake", modelID: "fake-stream")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.refreshModels()
        let gate = StartupSequencedCatalogGate()
        await model.registry.register(StartupSequencedCatalogProvider(gate: gate))
        let index = try #require(model.conversations.firstIndex { $0.id == conversation.id })
        model.conversations[index].providerID = "quota-document"
        model.conversations[index].modelID = "document-model"
        model.modelCatalogRefreshTimeout = .milliseconds(100)

        var refreshReturned = false
        let refresh = Task {
            await model.refreshModels(forceRefresh: true)
            refreshReturned = true
        }
        for _ in 0..<150 {
            if refreshReturned { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.attempts == 1)
        #expect(refreshReturned)
        #expect(!model.isLoadingModels)
        #expect(model.modelCatalogError != nil)
        await gate.release()
        await refresh.value
        #expect(!model.availableModels.contains { $0.id == "expired-model" })
    }

    @Test func stalledCatalogTimesOutOnceAndRecoversAfterLateResult() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Catalog wait", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupSequencedCatalogGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.modelCatalogRefreshTimeout = .milliseconds(100)
        await model.registry.register(StartupSequencedCatalogProvider(gate: gate))
        let bootstrap = Task { await model.bootstrap() }
        for _ in 0..<300 {
            if await gate.attempts > 0 && !model.isLoadingModels && model.modelCatalogError != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.attempts == 1)
        #expect(!model.isLoadingModels)
        let timeoutMessage = try #require(model.modelCatalogError)
        #expect(model.errorMessage == timeoutMessage)
        #expect(model.selectedConversationConfigurationError != nil)
        await model.refreshModels(forceRefresh: true)
        #expect(await gate.attempts == 1)
        #expect(!model.isLoadingModels)
        await gate.release()
        await bootstrap.value
        try await Task.sleep(for: .milliseconds(50))
        // Account restoration may schedule a fresh request after the timed-out
        // request completes. Only the latter's model must remain invisible.
        #expect(!model.availableModels.contains { $0.id == "expired-model" })
        if model.availableModels.isEmpty {
            #expect(model.modelCatalogError != nil)
        } else {
            #expect(await gate.attempts >= 2)
            #expect(model.availableModels.allSatisfy { $0.id == "document-model" })
        }
        await model.refreshModels(forceRefresh: true)
        #expect(!model.isLoadingModels)
        #expect(model.modelCatalogError == nil)
        #expect(model.errorMessage != timeoutMessage)
        #expect(model.availableModels.contains { $0.id == "document-model" })
        #expect(model.selectedConversationConfigurationError == nil)
    }

    @Test func explicitOverrideIsSettledBeforeModelStoresAndAllPathsShareIt() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let override = home.appending(path: "Explicit Root", directoryHint: .isDirectory)
        let context = try AppStartupContext.production(
            environment: ["FILICON_DATA_ROOT": override.path],
            bundleURL: home.appending(path: "Filicon.app"), homeDirectory: home
        )
        #expect(context.root == override.standardizedFileURL)
        #expect(context.settlement.reason == .dataRootOverride)
        let model = AppModel(startupContext: context, bootstrapImmediately: false)
        #expect(model.dataRoot == context.root)
        #expect(model.startupStorePaths.allSatisfy { $0.standardizedFileURL.path.hasPrefix(context.root.path + "/") })
        #expect(model.startupStorePaths.contains(context.root.appending(path: "conversations.json")))
        #expect(model.startupStorePaths.contains(context.root.appending(path: "quota")))
        #expect(model.startupStorePaths.contains(context.root.appending(path: ".cloud-run-recovery")))
    }

    @Test(arguments: ["", "relative/../secret?token=value"])
    func unsafeOverrideStopsBeforeOpeningDefaultData(raw: String) throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        do {
            _ = try AppStartupContext.production(environment: ["FILICON_DATA_ROOT": raw],
                bundleURL: home.appending(path: "Filicon.app"), homeDirectory: home)
            Issue.record("An invalid override must not open the default data directory")
        } catch {
            #expect(error is StartupContextError)
            #expect(!error.localizedDescription.contains("token=value"))
        }
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon OpenAI Fix Preview").path))
    }

    @Test func unsafeOverrideLaunchDoesNotConstructModel() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let launch = FiliconLaunchState {
            try AppStartupContext.production(environment: ["FILICON_DATA_ROOT": "relative/../private"], homeDirectory: home)
        }
        #expect(launch.model == nil)
        #expect(launch.failure != nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon OpenAI Fix Preview").path))
    }

    @Test func privateTemporaryDirectoryOverrideStaysOnItsValidatedPath() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let expectedPath = "/private/tmp/filicon-safe-root-\(UUID().uuidString)"
        let root = URL(fileURLWithPath: expectedPath, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try AppStartupContext.production(environment: ["FILICON_DATA_ROOT": expectedPath], homeDirectory: home)
        #expect(context.root.path == expectedPath)
        #expect(context.settlement.reason == .dataRootOverride)
        #expect(context.warning == nil)
    }

    @Test func symlinkOverrideDoesNotOpenEitherDestinationOrDefaultData() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let destination = home.appending(path: "destination", directoryHint: .isDirectory)
        let link = home.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
        do {
            _ = try AppStartupContext.production(environment: ["FILICON_DATA_ROOT": link.appending(path: "data").path], homeDirectory: home)
            Issue.record("A symlink override must not open any data directory")
        } catch {
            #expect(error is StartupContextError)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/Filicon OpenAI Fix Preview").path))
    }

    @Test(arguments: ["Filicon.app", "DerivedData/Build/Products/Debug/Filicon"])
    func packagedAndXcodeLaunchesUseOnlyFiliconDirectory(bundlePath: String) throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let foreign = home.appending(path: ".cursor/sand")
        let canonical = home.appending(path: "Library/Application Support/Filicon")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        let oldData = Data("do not read or move this data".utf8)
        try oldData.write(to: foreign.appending(path: "settings.json"))
        // Even a live foreign host must not change which Filicon directory opens.
        try Data("\(ProcessInfo.processInfo.processIdentifier)".utf8).write(to: foreign.appending(path: "host.lock"))
        let existing = Data("existing Filicon data".utf8)
        try existing.write(to: canonical.appending(path: "conversations.sqlite3"))
        let context = try AppStartupContext.production(environment: [:], bundleURL: home.appending(path: bundlePath), homeDirectory: home)
        #expect(context.root.path == canonical.path)
        #expect(context.settlement.route == .canonical)
        #expect(context.warning == nil)
        #expect(try Data(contentsOf: canonical.appending(path: "conversations.sqlite3")) == existing)
        #expect(try Data(contentsOf: foreign.appending(path: "settings.json")) == oldData)
        #expect(!FileManager.default.fileExists(atPath: foreign.appending(path: StartupDataRootSettler.markerFilename).path))
        #expect(!FileManager.default.fileExists(atPath: canonical.appending(path: "settings.json").path))
    }

    @Test func freshStartupIgnoresForeignSymlink() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let foreign = home.appending(path: ".cursor")
        let target = home.appending(path: "OtherApp")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: foreign, withDestinationURL: target)
        let context = try AppStartupContext.production(environment: [:], homeDirectory: home)
        #expect(context.settlement.reason == .canonicalFresh)
        #expect(context.root.path == home.appending(path: "Library/Application Support/Filicon").path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test(arguments: ["root", "parent", "marker"])
    func unsafeCanonicalPathStopsBeforeConstructingStores(location: String) throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let canonical = home.appending(path: "Library/Application Support/Filicon")
        let target = home.appending(path: "untouched")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link: URL
        if location == "root" { link = canonical }
        else if location == "parent" { link = canonical.deletingLastPathComponent() }
        else { link = canonical.appending(path: StartupDataRootSettler.markerFilename) }
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let launch = FiliconLaunchState {
            try AppStartupContext.production(environment: [:], homeDirectory: home)
        }
        #expect(launch.model == nil)
        #expect(launch.failure != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".cursor").path))
    }

    @Test func quotaWriterReconcilesReservesCommitsAndRollsBackFailedWrite() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let probe = StartupOperationProbe()
        let initial = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: 4, generation: 1)
        let usage = try await writer.reconcile([initial])
        #expect(usage.committedBytes == 4)
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data(repeating: 1, count: 8)) {
            try await probe.run()
        }
        #expect(await ledger.record(scope: "state", key: "settings.json")?.byteCount == 8)
        await #expect(throws: (any Error).self) {
            _ = try await writer.perform(scope: "state", key: "failed.json", data: Data(repeating: 2, count: 7)) {
                try await probe.run(failing: true)
            }
        }
        #expect(await ledger.record(scope: "state", key: "failed.json") == nil)
        #expect(await ledger.usage().reservationCount == 0)
    }

    @Test func unavailableQuotaAuthorityBlocksWritesAndRecoversAfterRepair() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let quota = root.appending(path: "quota")
        try FileManager.default.createDirectory(at: quota, withIntermediateDirectories: true)
        let ledgerFile = quota.appending(path: "storage-quota-v1.json")
        let corrupt = Data("invalid quota ledger".utf8)
        try corrupt.write(to: ledgerFile)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let blocked = await model.createAgent(name: "Must not be saved", summary: "", instructions: "",
            providerID: "fixture", modelID: "test")
        #expect(blocked == nil)
        #expect(!model.agents.contains { $0.name == "Must not be saved" })
        #expect(try Data(contentsOf: ledgerFile) == corrupt)
        #expect(model.errorMessage != nil)
        // Repair is isolated to this fixture. A later write must re-open the
        // quota authority instead of remaining permanently unavailable.
        try FileManager.default.removeItem(at: ledgerFile)
        let recovered = await model.createAgent(name: "After repair", summary: "", instructions: "",
            providerID: "fixture", modelID: "test")
        #expect(recovered != nil)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentRecord(scope: "workflow", key: "agent-After repair") != nil)
    }

    @Test func temporarilyLockedQuotaAuthorityBlocksWritesAndReopensAfterRelease() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try StorageQuotaLedger.live(dataRoot: root)
        let marker = root.appending(path: "quota-lock-ready")
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", root.appending(path: "quota/.storage-quota.lock").path, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: marker.path) else { Issue.record("The child did not lock the ledger"); return }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let blocked = await model.createAgent(name: "Blocked while locked", summary: "", instructions: "",
            providerID: "fixture", modelID: "test")
        #expect(blocked == nil)
        #expect(!model.agents.contains { $0.name == "Blocked while locked" })
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        let recovered = await model.createAgent(name: "After unlock", summary: "", instructions: "",
            providerID: "fixture", modelID: "test")
        #expect(recovered != nil)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentRecord(scope: "workflow", key: "agent-After unlock") != nil)
    }

    @Test func quotaWriterSerializesSameRecordWithoutBlockingOtherRecords() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger), gate = StartupQuotaScanGate()
        let firstProbe = StartupOperationProbe(), secondProbe = StartupOperationProbe(), otherProbe = StartupOperationProbe()
        defer { Task { await gate.release() } }
        let first = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data("first".utf8)) {
                await gate.pauseOnce()
                try await firstProbe.run()
            }
        }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let second = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data("second".utf8)) {
                try await secondProbe.run()
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await secondProbe.calls == 0)
        try await writer.perform(scope: "conversation", key: "other", data: Data("other".utf8)) {
            try await otherProbe.run()
        }
        #expect(await otherProbe.calls == 1)
        await gate.release()
        try await first.value
        try await second.value
        #expect(await firstProbe.calls == 1)
        #expect(await secondProbe.calls == 1)
        let record = try #require(try await ledger.currentRecord(scope: "conversation", key: "same"))
        #expect(record.byteCount == 6)
        #expect(record.generation == 2)
    }

    @Test func cancellingAQueuedQuotaWriteDoesNotRunOrBlockTheNextWrite() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger), gate = StartupQuotaScanGate()
        let cancelledProbe = StartupOperationProbe(), followingProbe = StartupOperationProbe(), cancellation = StartupOperationProbe()
        defer { Task { await gate.release() } }
        let first = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data("first".utf8)) {
                await gate.pauseOnce()
            }
        }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let cancelled = Task {
            do {
                try await writer.perform(scope: "conversation", key: "same", data: Data("cancelled".utf8)) {
                    try await cancelledProbe.run()
                }
                Issue.record("Cancelled queued write unexpectedly completed")
            } catch is CancellationError { try? await cancellation.run() }
            catch { Issue.record("Unexpected queued write error: \(error)") }
        }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        for _ in 0..<500 where await cancellation.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await cancellation.calls == 1)
        #expect(await cancelledProbe.calls == 0)
        let following = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data("next".utf8)) {
                try await followingProbe.run()
            }
        }
        await gate.release()
        try await first.value
        await cancelled.value
        try await following.value
        #expect(await followingProbe.calls == 1)
        #expect(try await ledger.currentRecord(scope: "conversation", key: "same")?.byteCount == 4)
    }

    @Test(arguments: [true, false])
    func unavailableQuotaPreservesDirectDraftWithoutPhantomMessages(corruptBeforeStartup: Bool) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let quota = root.appending(path: "quota")
        try FileManager.default.createDirectory(at: quota, withIntermediateDirectories: true)
        let ledger = quota.appending(path: "storage-quota-v1.json")
        if corruptBeforeStartup { try Data("invalid quota ledger".utf8).write(to: ledger) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selection = conversation.id
        await model.refreshModels()
        let before = try #require(try await store.conversation(id: conversation.id))
        if !corruptBeforeStartup { try Data("invalid quota ledger".utf8).write(to: ledger) }
        model.draft = "Keep this draft"
        model.send()
        for _ in 0..<250 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Keep this draft")
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        #expect(visible.messages == before.messages)
        let stored = try #require(try await store.conversation(id: conversation.id))
        #expect(stored.messages == before.messages)
        #expect(model.errorMessage != nil)
    }

    @Test func directSendDoesNotRestoreDraftAfterDurableSaveReportsQuotaError() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), retryGate = StartupRetryGate()
        defer { Task { await retryGate.open() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await retryGate.wait() })
        await model.bootstrap()
        model.selection = conversation.id
        await model.refreshModels()
        model.draft = "Already saved"
        fault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<250 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let stored = try #require(try await store.conversation(id: conversation.id))
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        #expect(stored.messages.contains { $0.role == .user && $0.text == "Already saved" })
        // SQLite can round-trip timestamps at a different precision; identity,
        // payload, and delivery state are the relevant send invariants here.
        #expect(visible.messages.map(\.id) == stored.messages.map(\.id))
        #expect(visible.messages.map(\.text) == stored.messages.map(\.text))
        #expect(visible.messages.last?.deliveryStatus == .failed)
        #expect(stored.messages.last?.deliveryStatus == .queued)
        #expect(model.draft.isEmpty)
        #expect(model.errorMessage != nil)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentUsage().reservationCount == 1)
    }

    @Test func directSendContinuesOnceDurableQuotaCommitIsReplayed() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), probe = StartupOperationProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        await model.registry.register(FakeProvider(chunks: ["Recovered reply"], delay: .zero,
            observer: { _ in try? await probe.run() }))
        model.selection = conversation.id
        await model.refreshModels()
        model.draft = "Send once"
        fault.arm(.afterCommitPersist)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let stored = try #require(try await store.conversation(id: conversation.id))
        #expect(await probe.calls == 1)
        #expect(stored.messages.filter { $0.role == .user && $0.text == "Send once" }.count == 1)
        let response = try #require(stored.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .succeeded)
        #expect(response.text == "Recovered reply")
        #expect(model.draft.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func unresolvedDirectQuotaCommitBecomesRetryableAndPersistsAfterRecovery() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), gate = StartupRetryGate(), probe = StartupOperationProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(FakeProvider(chunks: ["Recovered reply"], delay: .zero,
            observer: { _ in try? await probe.run() }))
        model.selection = conversation.id
        await model.refreshModels()
        model.draft = "Already durable"
        fault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        #expect(await probe.calls == 0)
        #expect(model.draft.isEmpty && model.errorMessage != nil)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentUsage().reservationCount == 1)
        model.errorMessage = nil
        model.resend(messageID: response.id)
        #expect(!model.running.contains(conversation.id))
        #expect(model.errorMessage != nil)
        model.draft = "Keep this new draft"
        model.send()
        #expect(model.draft == "Keep this new draft")
        #expect(await probe.calls == 0)
        model.deleteMessage(id: response.id)
        #expect(model.conversations.first(where: { $0.id == conversation.id })?.messages.contains(where: { $0.id == response.id }) == true)
        model.errorMessage = nil
        model.renameConversation(id: conversation.id, title: "Renamed during recovery")
        for _ in 0..<500 where model.errorMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.errorMessage != nil)
        await gate.open()
        for _ in 0..<500 {
            let stored = try await store.conversation(id: conversation.id)
            if stored?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let stored = try #require(try await store.conversation(id: conversation.id))
        #expect(stored.title == "Renamed during recovery")
        #expect(stored.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed)
        #expect(stored.messages.filter { $0.role == .user && $0.text == "Already durable" }.count == 1)
        #expect(try await ledger.currentUsage().reservationCount == 0)
        // The durable row can become visible before the recovery task retires
        // its UI gate. Wait for the observable state that makes resend eligible.
        for _ in 0..<500 where model.isDirectMessageRecoveryPending(conversationID: conversation.id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isDirectMessageRecoveryPending(conversationID: conversation.id))
        model.resend(messageID: response.id)
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let resent = try #require(try await store.conversation(id: conversation.id))
        #expect(await probe.calls == 1)
        #expect(resent.messages.first(where: { $0.id == response.id })?.text == "Recovered reply")
        #expect(resent.messages.filter { $0.role == .user && $0.text == "Already durable" }.count == 1)
        #expect(model.draft == "Keep this new draft")
    }

    @Test func unresolvedDirectQuotaCommitDoesNotSaveAfterAccountTransition() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "fake", modelID: "fake-stream")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), gate = StartupRetryGate(), probe = StartupOperationProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(FakeProvider(chunks: ["Unexpected"], delay: .zero,
            observer: { _ in try? await probe.run() }))
        model.selection = conversation.id
        await model.refreshModels()
        model.draft = "Saved before switching"
        fault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        await model.cancelAutoReviewApprovals(nextAccountID: "another-account")
        await gate.open()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        for _ in 0..<500 {
            if try await ledger.currentUsage().reservationCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        let stored = try #require(try await store.conversation(id: conversation.id))
        #expect(stored.messages.first(where: { $0.id == response.id })?.deliveryStatus == .queued)
        #expect(await probe.calls == 0)
        #expect(try await ledger.currentUsage().reservationCount == 0)
    }

    @Test func unresolvedDirectQuotaCommitKeepsAttachmentReachableForRetry() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), gate = StartupRetryGate(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        model.errorMessage = nil
        let bytes = Data("Keep this file reachable".utf8), source = root.appending(path: "draft.txt")
        try bytes.write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Read this file"
        fault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let user = try #require(visible.messages.first(where: { $0.role == .user && $0.text == "Read this file" }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        #expect(try await references.uploads().allSatisfy { $0.metadata.id != metadata.id })
        #expect(await probe.requests.isEmpty)
        #expect(model.isDirectMessageRecoveryPending(conversationID: conversation.id))
        await gate.open()
        for _ in 0..<500 {
            let saved = try await store.conversation(id: conversation.id)
            if saved?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed)
        #expect(saved.messages.first(where: { $0.id == user.id })?.attachments.map(\.id) == [metadata.id])
        for _ in 0..<500 where model.isDirectMessageRecoveryPending(conversationID: conversation.id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isDirectMessageRecoveryPending(conversationID: conversation.id))
        model.resend(messageID: response.id)
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1, "error: \(model.errorMessage ?? "none"), status: \(model.selectedConversation?.messages.last?.deliveryError ?? "none")")
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
        let resent = try #require(try await store.conversation(id: conversation.id))
        #expect(resent.messages.first(where: { $0.id == response.id })?.deliveryStatus == .succeeded)
        #expect(resent.messages.filter { $0.role == .user && $0.text == "Read this file" }.count == 1)
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
    }

    @Test func attachmentReferenceFallbackRetiresUnconsumedUpload() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let quotaFault = StartupQuotaFault(), attachmentFault = StartupAttachmentFault(), gate = StartupRetryGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try quotaFault.inject($0) },
            attachmentFaultInjector: { try attachmentFault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = conversation.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Retain the referenced bytes".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Read this file"
        quotaFault.failCommitAfterReservation(times: 2)
        attachmentFault.failNext()
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        #expect(try await references.uploads().allSatisfy { $0.metadata.id != metadata.id })
        await gate.open()
        for _ in 0..<500 {
            if try await store.conversation(id: conversation.id)?.messages.last?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.conversation(id: conversation.id)?.messages.last?.deliveryStatus == .failed)
    }

    @Test func unresolvedQuotaAndAttachmentIndexWaitForBothRecoveries() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let quotaFault = StartupQuotaFault(), attachmentFault = StartupAttachmentFault(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try quotaFault.inject($0) },
            attachmentFaultInjector: { try attachmentFault.inject($0) },
            quotaReconciliationTick: { try await Task.sleep(for: .milliseconds(30)) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        let bytes = Data("Recover this attachment".utf8), source = root.appending(path: "document.txt")
        try bytes.write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Read this file"
        attachmentFault.setFailing(true)
        quotaFault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let user = try #require(visible.messages.first(where: { $0.role == .user && $0.text == "Read this file" }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        for _ in 0..<500 {
            if try await ledger.currentUsage().reservationCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await references.referenceCount(blobID: metadata.id) == 0)
        #expect(try await store.conversation(id: conversation.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .queued)
        model.resend(messageID: response.id)
        #expect(!model.running.contains(conversation.id))
        #expect(await probe.requests.isEmpty)
        attachmentFault.setFailing(false)
        for _ in 0..<500 {
            if try await store.conversation(id: conversation.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        for _ in 0..<500 {
            model.resend(messageID: response.id)
            if model.running.contains(conversation.id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.running.contains(conversation.id))
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1, "error: \(model.errorMessage ?? "none"), status: \(model.selectedConversation?.messages.last?.deliveryError ?? "none")")
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
    }

    @Test(arguments: [AttachmentLifecycleFaultPoint.beforeCommitDatabase, .afterCommitDatabase])
    func attachmentIndexFailureAfterSavedSendRecoversTheOriginalMessage(point: AttachmentLifecycleFaultPoint) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupAttachmentFault(), gate = StartupRetryGate(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        let bytes = Data("Attachment index must recover".utf8), source = root.appending(path: "document.txt")
        try bytes.write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Save this message"
        fault.setFailing(true, at: point)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let user = try #require(visible.messages.first(where: { $0.role == .user && $0.text == "Save this message" }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        #expect(model.draft.isEmpty)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        if point == .beforeCommitDatabase {
            #expect(try await references.uploads().contains(where: { $0.metadata.id == metadata.id }))
        } else {
            #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        }
        #expect(await probe.requests.isEmpty)
        fault.setFailing(false)
        await gate.open()
        for _ in 0..<500 {
            if try await store.conversation(id: conversation.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        for _ in 0..<500 {
            model.resend(messageID: response.id)
            if model.running.contains(conversation.id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.filter { $0.role == .user && $0.text == "Save this message" }.count == 1)
    }

    @Test(arguments: [AttachmentLifecycleFaultPoint.beforeCommitDatabase, .afterCommitDatabase])
    func partiallyCommittedAttachmentsRecoverTogetherWithoutDuplicatingTheMessage(point: AttachmentLifecycleFaultPoint) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupAttachmentFault(), gate = StartupRetryGate(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try fault.inject($0) }, quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        let firstBytes = Data("First document".utf8), secondBytes = Data("Second document".utf8)
        let firstURL = root.appending(path: "first.txt"), secondURL = root.appending(path: "second.txt")
        try firstBytes.write(to: firstURL); try secondBytes.write(to: secondURL)
        model.importAttachments([firstURL, secondURL])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let attachments = model.pendingAttachments
        #expect(attachments.count == 2)
        let first = try #require(attachments.first), second = try #require(attachments.last)
        fault.failAfterSuccessfulCommits(1, at: point)
        model.draft = "Read both documents"
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let visible = try #require(model.conversations.first(where: { $0.id == conversation.id }))
        let user = try #require(visible.messages.first(where: { $0.role == .user && $0.text == "Read both documents" }))
        let response = try #require(visible.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.referenceCount(blobID: first.id) == 1)
        if point == .beforeCommitDatabase {
            #expect(try await references.referenceCount(blobID: second.id) == 0)
            #expect(try await references.uploads().map(\.metadata.id) == [second.id])
        } else {
            #expect(try await references.referenceCount(blobID: second.id) == 1)
            #expect(try await references.uploads().isEmpty)
        }
        #expect(await probe.requests.isEmpty)
        fault.setFailing(false)
        await gate.open()
        for _ in 0..<500 {
            if try await store.conversation(id: conversation.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.referenceCount(blobID: first.id) == 1)
        #expect(try await references.referenceCount(blobID: second.id) == 1)
        #expect(try await references.uploads().isEmpty)
        for _ in 0..<500 {
            model.resend(messageID: response.id)
            if model.running.contains(conversation.id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [firstBytes, secondBytes])
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.filter { $0.role == .user && $0.text == "Read both documents" }.count == 1)
    }

    @Test func switchingConversationsKeepsAttachmentAndReplyDraftsSeparate() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let message = ChatMessage(role: .user, text: "Earlier message")
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model", messages: [message])
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = first.id
        await model.refreshModels()
        let source = root.appending(path: "shared.txt")
        try Data("Same content in separate drafts".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.beginReply(to: message.id)
        model.selection = second.id
        #expect(model.pendingAttachments.isEmpty)
        #expect(model.replyingToMessageID == nil)
        await model.refreshModels()
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().count == 2)
        model.selection = first.id
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        #expect(model.replyingToMessageID == message.id)
        model.removePendingAttachment(id: metadata.id)
        for _ in 0..<500 {
            if try await references.uploads().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.uploads().count == 1)
        model.selection = second.id
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        let attachmentStore = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await attachmentStore.data(for: metadata) == Data("Same content in separate drafts".utf8))
    }

    @Test func deletingConversationDiscardsOnlyItsOwnDraftUpload() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        let source = root.appending(path: "shared.txt")
        let bytes = Data("Two independent draft owners".utf8)
        try bytes.write(to: source)
        model.selection = first.id
        await model.refreshModels()
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.selection = second.id
        await model.refreshModels()
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().count == 2)
        model.deleteConversation(id: first.id)
        for _ in 0..<500 {
            if try await references.uploads().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.uploads().count == 1)
        #expect(model.selection == second.id)
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        let attachmentStore = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await attachmentStore.data(for: metadata) == bytes)
    }

    @Test func attachmentImportFinishingAfterNavigationStaysWithItsOriginalConversation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = first.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("The original conversation owns this draft".utf8).write(to: source)
        model.importAttachments([source])
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        model.selection = second.id
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.isEmpty)
        model.selection = first.id
        let metadata = try #require(model.pendingAttachments.first)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().map(\.metadata.id) == [metadata.id])
    }

    @Test func sendingWaitsForTheSelectedConversationAttachmentImport() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt"), bytes = Data("The intended file".utf8)
        try bytes.write(to: source)
        model.importAttachments([source])
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        model.draft = "Read this attachment"
        model.send()
        #expect(!model.running.contains(conversation.id))
        #expect(model.draft == "Read this attachment")
        #expect(await probe.requests.isEmpty)
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        let saved = try #require(try await store.conversation(id: conversation.id))
        let user = try #require(saved.messages.first(where: { $0.role == .user && $0.text == "Read this attachment" }))
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
    }

    @Test func anotherConversationCanSendWhileAnImportIsPending() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = first.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Only for the first chat".utf8).write(to: source)
        model.importAttachments([source])
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        model.selection = second.id
        await model.refreshModels()
        // The second conversation may have its own asynchronous draft lookup;
        // it must finish while the first import remains deliberately paused.
        for _ in 0..<200 where model.isImportingAttachments(in: second.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.isImportingAttachments(in: first.id))
        #expect(!model.isImportingAttachments(in: second.id))
        model.draft = "Independent message"
        model.send()
        for _ in 0..<500 where model.running.contains(second.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        #expect(requests.first?.conversationID == second.id)
        #expect(requests.first?.attachmentsByMessageID.isEmpty == true)
        #expect(model.isImportingAttachments(in: first.id))
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        model.selection = first.id
        #expect(model.pendingAttachments.count == 1)
    }

    @Test func overlappingImportsStayBusyUntilBothHaveFinished() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate(), secondGate = StartupSecondImportGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) },
            attachmentImportCheckpoint: { await secondGate.checkpoint($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = conversation.id
        await model.refreshModels()
        let first = root.appending(path: "first.txt"), second = root.appending(path: "second.txt")
        try Data("First import".utf8).write(to: first)
        try Data("Second import".utf8).write(to: second)
        model.importAttachments([first])
        let firstEntered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal(); gate.resume.signal(); Task { await secondGate.release() } }
        try #require(firstEntered)
        model.importAttachments([second])
        for _ in 0..<500 where !(await secondGate.waiting) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await secondGate.waiting)
        gate.resume.signal()
        for _ in 0..<500 where model.pendingAttachments.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.count == 1)
        #expect(model.isImportingAttachments)
        gate.resume.signal()
        await secondGate.release()
        for _ in 0..<500 where model.pendingAttachments.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.count == 2)
        #expect(!model.isImportingAttachments)
    }

    @Test func acceptedVoiceImportAfterNavigationStaysWithItsConversation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "voice-fixture", modelID: "voice-model")
        let second = Conversation(title: "Second", providerID: "voice-fixture", modelID: "voice-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate(), recorder = StartupVoiceRecorder(root: root)
        let voice = VoiceComposerController(recorder: recorder, transcriber: StartupVoiceTranscriber(), tickNanoseconds: 10_000_000_000)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, voiceComposer: voice,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupVoiceProvider())
        model.selectRoute(.conversation(first.id))
        await model.refreshModels()
        voice.startRecording()
        for _ in 0..<500 where !voice.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        voice.stopAndTranscribe()
        for _ in 0..<500 where voice.phase != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let oldURL = try #require(voice.result?.recording.fileURL)
        model.acceptVoiceResult()
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        model.selectRoute(.conversation(second.id))
        model.draft = "Other draft"
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(voice.phase == .idle && voice.result == nil)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(model.draft == "Other draft" && model.pendingAttachments.isEmpty)
        model.selectRoute(.conversation(first.id))
        for _ in 0..<500 where model.draft != "Voice transcript" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Voice transcript")
        #expect(model.pendingAttachments.count == 1)
    }

    @Test(arguments: ["retry", "discard", "account"])
    func staleVoiceImportCannotConsumeAnotherRecordingOrCrossAccount(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "voice-fixture", modelID: "voice-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate(), recorder = StartupVoiceRecorder(root: root)
        let voice = VoiceComposerController(recorder: recorder, transcriber: StartupVoiceTranscriber(), tickNanoseconds: 10_000_000_000)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, voiceComposer: voice,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupVoiceProvider())
        model.selection = conversation.id
        await model.refreshModels()
        voice.startRecording()
        for _ in 0..<500 where !voice.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        voice.stopAndTranscribe()
        for _ in 0..<500 where voice.phase != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let oldID = try #require(voice.resultID)
        model.acceptVoiceResult()
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        if mode == "retry" {
            voice.retry()
            for _ in 0..<500 where !voice.isRecording { try await Task.sleep(for: .milliseconds(10)) }
            voice.stopAndTranscribe()
            for _ in 0..<500 where voice.phase != .ready { try await Task.sleep(for: .milliseconds(10)) }
            #expect(voice.resultID != oldID)
        } else if mode == "discard" {
            voice.cancel()
        } else {
            await model.cancelAutoReviewApprovals(nextAccountID: "another-account")
        }
        let expectedID = voice.resultID
        let expectedURL = voice.result?.recording.fileURL
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(voice.phase == (mode == "discard" ? .idle : .ready))
        #expect(voice.resultID == expectedID)
        if let expectedURL { #expect(FileManager.default.fileExists(atPath: expectedURL.path)) }
        #expect(model.pendingAttachments.isEmpty)
        #expect(model.draft.isEmpty)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().isEmpty)
        voice.cancel()
    }

    @Test func attachmentImportFinishingAfterAccountTransitionIsDiscarded() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = conversation.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Only the original account approved this draft".utf8).write(to: source)
        model.importAttachments([source])
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        await model.cancelAutoReviewApprovals(nextAccountID: "another-account")
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().isEmpty)
        #expect(model.pendingAttachments.isEmpty)
    }

    @Test func attachmentImportFinishingAfterConversationDeletionIsDiscarded() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupAttachmentImportGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = conversation.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("A deleted draft".utf8).write(to: source)
        model.importAttachments([source])
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: gate.entered.wait(timeout: .now() + 5) == .success) }
        }
        defer { gate.resume.signal() }
        try #require(entered)
        model.deleteConversation(id: conversation.id)
        gate.resume.signal()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().isEmpty)
        #expect(model.pendingAttachments.isEmpty)
        #expect(!model.conversations.contains(where: { $0.id == conversation.id }))
    }

    @Test func draftSaveFailureIsReportedAndCanRecoverAfterRepair() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let id = try #require(model.selection)
        let path = root.appending(path: "composer-drafts.json"), corrupt = Data("{invalid".utf8)
        let scoped = ComposerDraftStore.scopedURL(for: path)
        try corrupt.write(to: scoped, options: .atomic)
        model.errorMessage = nil
        model.draft = "Unsaved draft stays visible"
        for _ in 0..<500 where model.errorMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.errorMessage != nil)
        #expect(model.draft == "Unsaved draft stays visible")
        #expect(try Data(contentsOf: scoped) == corrupt)
        try Data("{}".utf8).write(to: scoped, options: .atomic)
        model.errorMessage = nil
        model.draft = "Saved after repair"
        let reopened = ComposerDraftStore(url: path)
        for _ in 0..<500 {
            if try await reopened.draft(for: id, accountID: "local") == "Saved after repair" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await reopened.draft(for: id, accountID: "local") == "Saved after repair")
        #expect(model.errorMessage == nil)
    }

    @Test func textDraftsRemainPrivateAcrossAccountChanges() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        _ = try #require(model.selection)
        model.settings.accountScope = "account-a"
        model.draft = "private draft for account A"
        let file = root.appending(path: "composer-drafts-v2.json")
        for _ in 0..<500 {
            if (try? String(contentsOf: file, encoding: .utf8).contains("private draft for account A")) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try String(contentsOf: file, encoding: .utf8).contains("private draft for account A"))
        model.settings.accountScope = "account-b"
        #expect(model.draft.isEmpty)
        model.draft = "private draft for account B"
        for _ in 0..<500 {
            if (try? String(contentsOf: file, encoding: .utf8).contains("private draft for account B")) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        model.settings.accountScope = "account-a"
        for _ in 0..<500 where model.draft != "private draft for account A" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "private draft for account A")
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        reopened.settings.accountScope = "account-b"
        for _ in 0..<500 where reopened.draft != "private draft for account B" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.draft == "private draft for account B")
        reopened.settings.accountScope = "account-a"
        for _ in 0..<500 where reopened.draft != "private draft for account A" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.draft == "private draft for account A")
    }

    @Test func unsavedDraftSurvivesAccountSwitchInMemoryUntilStorageIsRepaired() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let id = try #require(model.selection)
        model.settings.accountScope = "account-a"
        let url = root.appending(path: "composer-drafts.json")
        let scoped = ComposerDraftStore.scopedURL(for: url)
        try Data("{broken".utf8).write(to: scoped, options: .atomic)
        model.errorMessage = nil
        model.draft = "Unsaved account A text"
        for _ in 0..<500 where model.errorMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.errorMessage != nil)
        model.settings.accountScope = "account-b"
        #expect(model.draft.isEmpty)
        try Data("{}".utf8).write(to: scoped, options: .atomic)
        model.settings.accountScope = "account-a"
        for _ in 0..<500 where model.draft != "Unsaved account A text" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Unsaved account A text")
        let drafts = ComposerDraftStore(url: url)
        for _ in 0..<500 {
            if try await drafts.draft(for: id, accountID: "account-a") == "Unsaved account A text" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await drafts.draft(for: id, accountID: "account-a") == "Unsaved account A text")
        #expect(try await drafts.draft(for: id, accountID: "account-b").isEmpty)
    }

    @Test func unassignedDraftNeedsAnExplicitAccountChoiceAndRetainsItsCopy() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let reply = ChatMessage(role: .user, text: "Original reply target")
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model", messages: [reply])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let old = ComposerDraft(text: "Old unassigned draft", replyToMessageID: reply.id)
        try await drafts.save(old, for: conversation.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft.isEmpty)
        #expect(model.hasUnassignedComposerDraft)
        #expect(model.stagedLegacyComposerDraft == nil)
        model.draft = "New text stays visible"
        await model.stageUnassignedComposerDraft()
        let staged = try #require(model.stagedLegacyComposerDraft)
        #expect(staged.draft == old)
        #expect(!model.hasUnassignedComposerDraft)
        await model.restoreStagedComposerDraft()
        #expect(model.draft == old.text)
        #expect(model.replyingToMessageID == reply.id)
        for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.preservedComposerDrafts.map(\.draft) == [ComposerDraft(text: "New text stays visible")])
        #expect(try await drafts.stagedLegacyDraft(for: conversation.id, accountID: "local") == staged)
        let oldScope = model.composerScopeEpoch
        model.settings.accountScope = "other-account"
        #expect(model.draft.isEmpty)
        #expect(model.stagedLegacyComposerDraft == nil)
        await model.discardStagedComposerDraft(staged, conversationID: conversation.id, accountID: "local", scopeEpoch: oldScope)
        #expect(try await drafts.stagedLegacyDraft(for: conversation.id, accountID: "local") == staged)
        model.settings.accountScope = nil
        for _ in 0..<500 where model.stagedLegacyComposerDraft == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == old.text)
        #expect(model.stagedLegacyComposerDraft == staged)
        await model.discardStagedComposerDraft(staged, conversationID: conversation.id, accountID: "local", scopeEpoch: model.composerScopeEpoch)
        #expect(model.stagedLegacyComposerDraft == nil)
        #expect(try await drafts.snapshot(for: conversation.id, accountID: "local").text == old.text)
    }

    @Test func typingWhileNavigatingDoesNotHideAnUnassignedDraftNotice() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First"), second = Conversation(title: "Second")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Old draft remains", for: first.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.conversation(second.id))
        model.selectRoute(.conversation(first.id))
        model.draft = "Typing a new draft"
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Typing a new draft")
        #expect(model.hasUnassignedComposerDraft)
        #expect(try await drafts.draft(for: first.id) == "Old draft remains")
    }

    @Test func restoringAnOlderDraftPreservesAnUnsavedCurrentEditAfterStorageRepair() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let url = root.appending(path: "composer-drafts.json"), drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Legacy version", for: conversation.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.hasUnassignedComposerDraft)
        await model.stageUnassignedComposerDraft()
        model.draft = "Persisted current"
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "Persisted current" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "Persisted current")
        let scoped = ComposerDraftStore.scopedURL(for: url), previous = try Data(contentsOf: scoped)
        try Data("{broken".utf8).write(to: scoped, options: .atomic)
        model.errorMessage = nil
        model.draft = "Unsaved current"
        let saveError = l10n("Could not save the draft. Check storage and try editing again.")
        for _ in 0..<500 where model.errorMessage != saveError { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.errorMessage == saveError)
        try previous.write(to: scoped, options: .atomic)
        await model.restoreStagedComposerDraft()
        #expect(model.draft == "Legacy version")
        let saved = try await drafts.preservedDrafts(for: conversation.id, accountID: "local")
        #expect(Set(saved.map(\.draft.text)) == Set(["Persisted current", "Unsaved current"]))
        #expect(try await drafts.stagedLegacyDraft(for: conversation.id, accountID: "local")?.draft.text == "Legacy version")
    }

    @Test func olderDraftRecoveryIsRenderedInTheActualChat() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Draft recovery")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("A previous draft with several lines of useful text.\nThe saved copy remains available.", for: conversation.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.hasUnassignedComposerDraft)
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for phase in ["unassigned", "staged", "preserved"] {
            if phase == "staged" {
                await model.stageUnassignedComposerDraft()
                try #require(model.stagedLegacyComposerDraft != nil)
            }
            if phase == "preserved" {
                try await drafts.save("Earlier account draft", for: conversation.id, accountID: "local")
                try await drafts.savePreservingExisting(ComposerDraft(text: "Current account draft"), cachedDrafts: [],
                    for: conversation.id, accountID: "local")
                model.draft = "Current account draft"
                model.setConversationWindowFocused(true)
                for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                try #require(model.preservedComposerDrafts.first?.draft.text == "Earlier account draft")
            }
            for (language, width, height) in [("en", 560.0, 720.0), ("zh-Hant", 560.0, 720.0)]
                + ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"].map({ ($0, 320.0, 720.0) })
                + ["en", "fr", "zh-Hant"].map({ ($0, 320.0, 520.0) }) {
                try await withUIRenderTurn(language: language) {
                    let chat = try #require(model.conversations.first(where: { $0.id == conversation.id }))
                    let host = NSHostingView(rootView: ChatDetailView(conversation: chat)
                        .environmentObject(model).environment(\.locale, Locale(identifier: language))
                        .environment(\.colorScheme, .light))
                    host.sizingOptions = []
                    host.appearance = NSAppearance(named: .aqua)
                    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = host.appearance
                    window.contentView = host
                    defer { window.contentView = nil }
                    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    #expect(!png.isEmpty)
                    if let output { try png.write(to: output.appending(path: "legacy-\(phase)-\(language)-\(Int(width))x\(Int(height)).png")) }
                }
            }
        }
    }

    @Test func focusingTheChatFindsAnOlderAppsNewDraftWithoutOverwritingTheSavedCopy() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let url = root.appending(path: "composer-drafts.json")
        let drafts = ComposerDraftStore(url: url)
        try await drafts.save("Earlier old draft", for: conversation.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.hasUnassignedComposerDraft)
        await model.stageUnassignedComposerDraft()
        let staged = try #require(model.stagedLegacyComposerDraft)
        try JSONEncoder().encode([conversation.id.uuidString: "Old app changed this later"]).write(to: url, options: .atomic)
        model.setConversationWindowFocused(true)
        for _ in 0..<500 where !model.hasUnassignedComposerDraft { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.hasUnassignedComposerDraft)
        #expect(model.stagedLegacyComposerDraft == staged)
        #expect(staged.draft.text == "Earlier old draft")
    }

    @Test func navigationDuringAccountDraftRestoreDoesNotEraseTheUnloadedDraft() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = Conversation(title: "First"), b = Conversation(title: "Second")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(a, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(b, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Existing account B draft", for: a.id, accountID: "account-b")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.conversation(a.id))
        model.settings.accountScope = "account-b"
        for _ in 0..<500 where model.draft != "Existing account B draft" { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.draft == "Existing account B draft")
        model.settings.accountScope = nil
        let lockURL = root.appending(path: ".composer-drafts.lock")
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)
        defer { flock(descriptor, LOCK_UN) }
        model.settings.accountScope = "account-b"
        model.selectRoute(.conversation(b.id))
        model.draft = "Later account B edit"
        flock(descriptor, LOCK_UN)
        for _ in 0..<500 {
            if try await drafts.draft(for: b.id, accountID: "account-b") == "Later account B edit" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: b.id, accountID: "account-b") == "Later account B edit")
        #expect(try await drafts.draft(for: a.id, accountID: "account-b") == "Existing account B draft")
    }

    @Test func typingBeforeAnExistingDraftLoadsPreservesBothVersions() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = Conversation(title: "First", updatedAt: .now)
        let b = Conversation(title: "Second", updatedAt: .distantPast)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(a, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(b, replacingLoadedMessageIDs: [], historyComplete: true)
        let url = root.appending(path: "composer-drafts.json"), drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Old draft must survive", for: b.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == a.id)
        model.selectRoute(.conversation(b.id))
        model.draft = "Newly typed draft"
        for _ in 0..<500 {
            if try await drafts.draft(for: b.id, accountID: "local") == "Newly typed draft" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.draft == "Newly typed draft")
        let bytes = try String(contentsOf: ComposerDraftStore.scopedURL(for: url), encoding: .utf8)
        #expect(bytes.contains("Old draft must survive"))
        #expect(bytes.contains("Newly typed draft"))
        for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let preserved = try #require(model.preservedComposerDrafts.first)
        #expect(preserved.draft.text == "Old draft must survive")
        await model.restorePreservedComposerDraft(preserved)
        #expect(model.draft == "Old draft must survive")
        for _ in 0..<500 where model.preservedComposerDrafts.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Set(try await drafts.preservedDrafts(for: b.id, accountID: "local").map(\.draft.text))
            == Set(["Old draft must survive", "Newly typed draft"]))
        await model.discardPreservedComposerDraft(preserved, conversationID: b.id, accountID: "local", scopeEpoch: model.composerScopeEpoch)
        #expect(model.preservedComposerDrafts.map(\.draft.text) == ["Newly typed draft"])
        #expect(try await drafts.draft(for: b.id, accountID: "local") == "Old draft must survive")
        let newCopy = try #require(model.preservedComposerDrafts.first)
        await model.restorePreservedComposerDraft(newCopy)
        #expect(model.draft == "Newly typed draft")
        for _ in 0..<500 where model.preservedComposerDrafts.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Set(model.preservedComposerDrafts.map(\.draft.text)) == Set(["Old draft must survive", "Newly typed draft"]))
    }

    @Test func rapidTypingBeforeDraftLoadsDoesNotSaveEveryKeystrokeAsAConflict() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = Conversation(title: "First", updatedAt: .now)
        let b = Conversation(title: "Second", updatedAt: .distantPast)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(a, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(b, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Previous complete draft", for: b.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == a.id)
        model.selectRoute(.conversation(b.id))
        model.draft = "N"
        model.draft = "Ne"
        model.draft = "New"
        for _ in 0..<500 {
            if try await drafts.draft(for: b.id, accountID: "local") == "New" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let preserved = try await drafts.preservedDrafts(for: b.id, accountID: "local")
        #expect(preserved.map(\.draft) == [ComposerDraft(text: "Previous complete draft")])
        #expect(model.draft == "New")
    }

    @Test func choosingReplyBeforeDraftLoadsPreservesThePreviousTextAndReply() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let previousReply = ChatMessage(role: .user, text: "Previous target")
        let newReply = ChatMessage(role: .user, text: "New target")
        let a = Conversation(title: "First", updatedAt: .now)
        let b = Conversation(title: "Second", messages: [previousReply, newReply], updatedAt: .distantPast)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(a, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(b, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let old = ComposerDraft(text: "Earlier text", replyToMessageID: previousReply.id)
        try await drafts.save(old, for: b.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == a.id)
        model.selectRoute(.conversation(b.id))
        model.beginReply(to: newReply.id)
        for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.replyingToMessageID == newReply.id)
        #expect(model.preservedComposerDrafts.map(\.draft) == [old])
        #expect(try await drafts.snapshot(for: b.id, accountID: "local") == ComposerDraft(replyToMessageID: newReply.id))
    }

    @Test func preservedDraftRemainsVisibleWhenTheSeparateLegacyFileIsCorrupt() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let a = Conversation(title: "First", updatedAt: .now)
        let b = Conversation(title: "Second", updatedAt: .distantPast)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(a, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(b, replacingLoadedMessageIDs: [], historyComplete: true)
        let url = root.appending(path: "composer-drafts.json"), drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save("Saved before navigation", for: b.id, accountID: "local")
        let corrupt = Data("{broken legacy file".utf8)
        try corrupt.write(to: url)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == a.id)
        model.selectRoute(.conversation(b.id))
        model.draft = "New input"
        for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.preservedComposerDrafts.map(\.draft) == [ComposerDraft(text: "Saved before navigation")])
        #expect(try Data(contentsOf: url) == corrupt)
        #expect(try await drafts.draft(for: b.id, accountID: "local") == "New input")
    }

    @Test func failedFirstEditPreservesCachedDraftWhenStorageRecoversAfterAccountSwitch() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let id = try #require(model.selection), url = root.appending(path: "composer-drafts.json")
        let drafts = ComposerDraftStore(url: url), scoped = ComposerDraftStore.scopedURL(for: url)
        model.settings.accountScope = "account-a"
        model.draft = "Cached version"
        for _ in 0..<500 {
            if try await drafts.draft(for: id, accountID: "account-a") == "Cached version" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: id, accountID: "account-a") == "Cached version")
        try Data("{invalid".utf8).write(to: scoped, options: .atomic)
        model.settings.accountScope = "account-b"
        model.settings.accountScope = "account-a"
        model.errorMessage = nil
        model.draft = "New version"
        let saveError = l10n("Could not save the draft. Check storage and try editing again.")
        for _ in 0..<500 where model.errorMessage != saveError { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.errorMessage == saveError)
        try Data("{}".utf8).write(to: scoped, options: .atomic)
        model.settings.accountScope = "account-b"
        model.settings.accountScope = "account-a"
        for _ in 0..<500 where model.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "New version")
        #expect(model.preservedComposerDrafts.map(\.draft) == [ComposerDraft(text: "Cached version")])
        #expect(try await drafts.draft(for: id, accountID: "account-a") == "New version")
        #expect(try await drafts.draft(for: id, accountID: "account-b").isEmpty)
    }

    @Test func loadedComposerEditsFromAnotherInstancePreserveBothDrafts() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Shared conversation")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let second = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await second.bootstrap()
        try #require(first.isCurrentComposerDraftReady && second.isCurrentComposerDraftReady)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        first.draft = "First instance input"
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "First instance input" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "First instance input")
        second.draft = "Second instance input"
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "Second instance input" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "Second instance input")
        #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").map(\.draft.text) == ["First instance input"])
        for _ in 0..<500 where second.preservedComposerDrafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(second.preservedComposerDrafts.map(\.draft.text) == ["First instance input"])
        first.draft = "First instance continues"
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "First instance continues" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "First instance continues")
        #expect(Set(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").map(\.draft.text))
            == Set(["First instance input", "Second instance input"]))
    }

    @Test func stoppingDuringDirectSendPreparationDoesNotStartInference() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            directSendPreparationCheckpoint: { _ in await gate.pauseOnce() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        await model.refreshModels()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        model.draft = "Keep this unsent message"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "Keep this unsent message" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "Keep this unsent message")
        model.send()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        model.cancel()
        await gate.release()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.isEmpty)
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(!saved.messages.contains(where: { $0.text == "Keep this unsent message" }))
        #expect(model.draft == "Keep this unsent message")
    }

    @Test(arguments: [false, true])
    func cancelledComposerSendPreservesLaterInputAndOriginalCopy(replyOnly: Bool) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let reply = ChatMessage(role: .assistant, text: "Earlier reply target")
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model", messages: [reply])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            directSendPreparationCheckpoint: { _ in await gate.pauseOnce() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        await model.refreshModels()
        model.draft = "Original message"
        model.send()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        #expect(try await drafts.pendingSends(accountID: "local").count == 1)
        let second = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await second.bootstrap()
        #expect(try await drafts.pendingSends(accountID: "local").count == 1)
        if replyOnly { model.replyingToMessageID = reply.id }
        else { model.draft = "New message" }
        model.cancel()
        await gate.release()
        for _ in 0..<500 {
            if try await drafts.pendingSends(accountID: "local").isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await drafts.pendingSends(accountID: "local").isEmpty)
        #expect(try await drafts.draft(for: conversation.id, accountID: "local") == (replyOnly ? "" : "New message"))
        #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").map(\.draft.text) == ["Original message"])
        #expect(model.draft == (replyOnly ? "" : "New message"))
        #expect(model.replyingToMessageID == (replyOnly ? reply.id : nil))
        #expect(await probe.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func startupReconcilesDeadComposerSenderAgainstTheDurableTranscript(committed: Bool) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let messageID = UUID(), reply = ChatMessage(role: .assistant, text: "Earlier message")
        let draft = ComposerDraft(text: "  Interrupted send  ", replyToMessageID: reply.id)
        let user = ChatMessage(id: messageID, role: .user, text: "Interrupted send", replyToMessageID: reply.id)
        let conversation = Conversation(title: "Conversation", messages: committed ? [reply, user] : [reply])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let pending = PendingComposerSend(conversationID: conversation.id, messageID: messageID, accountID: "local",
            draft: draft, processID: Int32.max, processStartSeconds: nil, processStartMicroseconds: nil)
        try await drafts.save(draft, for: conversation.id, accountID: "local")
        try await drafts.beginSend(pending)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(try await drafts.pendingSends(accountID: "local").isEmpty)
        if committed {
            #expect(model.draft.isEmpty)
            #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").isEmpty)
        } else {
            #expect(model.draft == draft.text)
            #expect(model.replyingToMessageID == reply.id)
            #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").map(\.draft) == [draft])
        }
        #expect((try await store.conversation(id: conversation.id))?.messages.filter { $0.id == messageID }.count == (committed ? 1 : 0))
    }

    @Test func startupDoesNotRecoverAStillRunningComposerSender() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let identity = try #require(AttachmentSendProcessIdentity.capture(pid: child.processIdentifier))
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let pending = PendingComposerSend(conversationID: conversation.id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "Still owned by a live sender"), processID: child.processIdentifier,
            processStartSeconds: identity.startSeconds, processStartMicroseconds: identity.startMicroseconds)
        try await drafts.save(pending.draft, for: conversation.id, accountID: "local")
        try await drafts.beginSend(pending)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.draft.isEmpty)
        #expect(try await drafts.pendingSends(accountID: "local") == [pending])
        #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func killedSenderRecoversActualAppModelDraftOnRestart(committed: Bool, concurrentDraft: Bool) async throws {
        let environment = ProcessInfo.processInfo.environment
        if let childRoot = environment["FILICON_COMPOSER_CRASH_CHILD_ROOT"] {
            guard committed == (environment["FILICON_COMPOSER_CRASH_COMMITTED"] == "1"),
                  concurrentDraft == (environment["FILICON_COMPOSER_CRASH_CONCURRENT"] == "1") else { return }
            let root = URL(fileURLWithPath: childRoot, isDirectory: true)
            let gate = StartupQuotaScanGate()
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                directSendPreparationCheckpoint: { _ in if !committed { await gate.pauseOnce() } })
            await model.bootstrap()
            await model.registry.register(StartupCrashGateProvider(gate: gate))
            await model.refreshModels()
            let conversation = try #require(model.selectedConversation)
            let reply = try #require(conversation.messages.first)
            model.replyingToMessageID = reply.id
            model.draft = "  Actual interrupted send  "
            model.send()
            for _ in 0..<1_000 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
            try #require(await gate.entered)
            try Data("ready".utf8).write(to: root.appending(path: "sender-ready"), options: .atomic)
            while true { try await Task.sleep(for: .seconds(1)) }
        }

        let arguments = ProcessInfo.processInfo.arguments
        let bundleArgument = try #require(arguments.firstIndex(of: "--test-bundle-path"))
        let bundlePath = arguments[arguments.index(after: bundleArgument)]
        let executable = try #require(arguments.first)
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let reply = ChatMessage(role: .assistant, text: "Reply target")
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model", messages: [reply])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = ["--test-bundle-path", bundlePath, "--filter",
            "StartupRecoveryAppIntegrationTests/killedSenderRecoversActualAppModelDraftOnRestart", "--no-parallel",
            bundlePath, "--testing-library", "swift-testing"]
        var childEnvironment = environment
        childEnvironment["FILICON_COMPOSER_CRASH_CHILD_ROOT"] = root.path
        childEnvironment["FILICON_COMPOSER_CRASH_COMMITTED"] = committed ? "1" : "0"
        childEnvironment["FILICON_COMPOSER_CRASH_CONCURRENT"] = concurrentDraft ? "1" : "0"
        child.environment = childEnvironment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) } }
        let ready = root.appending(path: "sender-ready")
        for _ in 0..<1_000 where child.isRunning && !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(child.isRunning && FileManager.default.fileExists(atPath: ready.path))
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let pending = try #require(try await drafts.pendingSends(accountID: "local").first)
        #expect(pending.processID == child.processIdentifier)
        #expect(pending.draft == ComposerDraft(text: "  Actual interrupted send  ", replyToMessageID: reply.id))
        let beforeKill = try #require(try await store.conversation(id: conversation.id))
        let savedUser = beforeKill.messages.first { $0.id == pending.messageID }
        #expect((savedUser != nil) == committed)
        if let savedUser {
            #expect(savedUser.text == "Actual interrupted send")
            #expect(savedUser.replyToMessageID == reply.id)
        }
        if concurrentDraft {
            let other = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            await other.bootstrap()
            #expect(try await drafts.pendingSends(accountID: "local") == [pending])
            other.draft = "New concurrent draft"
            for _ in 0..<500 {
                if try await drafts.draft(for: conversation.id, accountID: "local") == "New concurrent draft" { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "New concurrent draft")
        }
        #expect(kill(child.processIdentifier, SIGKILL) == 0)
        for _ in 0..<1_000 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!child.isRunning)
        for _ in 0..<1_000 {
            if kill(child.processIdentifier, 0) != 0 && errno == ESRCH { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(kill(child.processIdentifier, 0) != 0 && errno == ESRCH)
        let restarted = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restarted.bootstrap()
        #expect(restarted.draft == (concurrentDraft ? "New concurrent draft" : (committed ? "" : pending.draft.text)))
        #expect(restarted.replyingToMessageID == (committed || concurrentDraft ? nil : reply.id))
        #expect(try await drafts.pendingSends(accountID: "local").isEmpty)
        #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").map(\.draft) == (committed ? [] : [pending.draft]))
        let afterRestart = try #require(try await store.conversation(id: conversation.id))
        #expect(afterRestart.messages.filter { $0.id == pending.messageID }.count == (committed ? 1 : 0))
    }

    @Test func mismatchedDurableMessageNeverConsumesPendingComposerText() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let messageID = UUID()
        let conversation = Conversation(title: "Conversation", messages: [ChatMessage(id: messageID, role: .user, text: "Different text")])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        let pending = PendingComposerSend(conversationID: conversation.id, messageID: messageID, accountID: "local",
            draft: ComposerDraft(text: "Must remain recoverable"), processID: Int32.max,
            processStartSeconds: nil, processStartMicroseconds: nil)
        try await drafts.save(pending.draft, for: conversation.id, accountID: "local")
        try await drafts.beginSend(pending)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.errorMessage != nil)
        #expect(try await drafts.pendingSends(accountID: "local") == [pending])
        #expect(try await drafts.preservedDrafts(for: conversation.id, accountID: "local").isEmpty)
    }

    @Test(arguments: ["account", "settings", "delete"])
    func revokingDirectSendPreparationDoesNotStartInference(action: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            directSendPreparationCheckpoint: { _ in await gate.pauseOnce() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        await model.refreshModels()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        model.draft = "Do not send after revocation"
        model.send()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        if action == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "another-account") }
        else if action == "settings" { model.settings.accountScope = "another-account" }
        else { model.deleteConversation(id: conversation.id) }
        await gate.release()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.isEmpty)
        let saved = try await store.conversation(id: conversation.id)
        #expect(saved?.messages.contains(where: { $0.text == "Do not send after revocation" }) != true)
    }

    @Test
    func unsentTextRemainsOnDiskDuringDirectSendPreparation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            directSendPreparationCheckpoint: { _ in await gate.pauseOnce() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await model.refreshModels()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        model.draft = "Recover this message after a crash"
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "Recover this message after a crash" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "Recover this message after a crash")
        model.send()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let draftFile = root.appending(path: "composer-drafts-v2.json")
        #expect(try await drafts.pendingSends(accountID: "local").map(\.draft.text) == ["Recover this message after a crash"])
        #expect(try String(contentsOf: draftFile, encoding: .utf8).contains("Recover this message after a crash"))
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
        await gate.release()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func stagedAttachmentSurvivesReopeningItsConversation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await first.refreshModels()
        let source = root.appending(path: "draft-document.txt")
        try Data("The unsent document".utf8).write(to: source)
        first.importAttachments([source])
        for _ in 0..<500 where first.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let original = try #require(first.pendingAttachments.first)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.selection == conversation.id)
        #expect(reopened.pendingAttachments.map(\.id) == [original.id])
        reopened.removePendingAttachment(id: original.id)
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.isEmpty)
        let again = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await again.bootstrap()
        for _ in 0..<500 where again.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(again.pendingAttachments.isEmpty)
    }

    @Test func importingTheSameFileDuringRestoreKeepsOneDurableAttachment() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let other = Conversation(title: "Other", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(other, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        first.selectRoute(.conversation(conversation.id))
        await first.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Same durable attachment".utf8).write(to: source)
        first.importAttachments([source])
        for _ in 0..<500 where first.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let id = try #require(first.pendingAttachments.first?.id)
        let gate = StartupArmedDraftLoadGate()
        defer { Task { await gate.release() } }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentDraftLoadCheckpoint: { id in if id == conversation.id { await gate.pauseIfArmed() } })
        await reopened.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await reopened.bootstrap()
        reopened.selectRoute(.conversation(other.id))
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        reopened.settings.scopeToAccount("temporary-account")
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        reopened.settings.clearAccountScope()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        await gate.arm()
        reopened.selectRoute(.conversation(conversation.id))
        await reopened.refreshModels(forceRefresh: true)
        try #require(reopened.selection == conversation.id)
        for _ in 0..<500 where reopened.selectedModel == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(reopened.selectedModel != nil)
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        reopened.importAttachments([source])
        try #require(reopened.attachmentImportsByConversation[conversation.id] == 2)
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        for _ in 0..<500 {
            if try await index.uploads().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let stagedCount = try await index.uploads().count
        if stagedCount != 2 {
            Issue.record("Expected the concurrent import to stage before recovery; count \(stagedCount), error \(reopened.errorMessage ?? "none"), active \(reopened.attachmentImportsByConversation)")
        }
        try #require(stagedCount == 2)
        await gate.release()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.map(\.id) == [id])
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        #expect(try await index.draftUploads(owner: owner).count == 1)
        #expect(try await index.uploads().count == 1)
    }

    @Test func recoveredAttachmentsStayWithTheirOwnConversationsAfterNavigation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let original = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await original.bootstrap()
        await original.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        original.selectRoute(.conversation(first.id))
        await original.refreshModels()
        let source = root.appending(path: "first.txt")
        try Data("First conversation only".utf8).write(to: source)
        original.importAttachments([source])
        for _ in 0..<500 where original.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let id = try #require(original.pendingAttachments.first?.id)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        reopened.selectRoute(.conversation(second.id))
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.isEmpty)
        reopened.selectRoute(.conversation(first.id))
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.map(\.id) == [id])
        reopened.selectRoute(.conversation(second.id))
        #expect(reopened.pendingAttachments.isEmpty)
    }

    @Test func deletingAnUnopenedConversationRemovesItsRecoveredAttachmentClaim() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 2_000))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let staged = try await lifecycle.stage(data: Data("Delete only the first draft".utf8),
            filename: "first.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: first.id)
        try await lifecycle.claimDraft(staged, owner: owner)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        try #require(reopened.selection == second.id)
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.draftUploads(owner: owner).count == 1)
        reopened.deleteConversation(id: first.id)
        for _ in 0..<500 {
            if try await store.conversation(id: first.id) == nil, try await index.draftUploads(owner: owner).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.conversation(id: first.id) == nil)
        #expect(try await index.draftUploads(owner: owner).isEmpty)
        #expect(reopened.selection == second.id && reopened.pendingAttachments.isEmpty)
    }

    @Test(arguments: ["unchanged", "edited", "navigated"])
    func sendWaitsForDraftAttachmentRestoreWithoutSendingChangedInput(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 2_000))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentDraftLoadCheckpoint: { id in if id == first.id { await gate.pauseOnce() } })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selectRoute(.conversation(second.id))
        await model.refreshModels()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }

        model.selectRoute(.conversation(first.id))
        await model.refreshModels()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        model.draft = "Original send request"
        var invoked = false
        let send = Task { invoked = true; await model.sendButtonTapped() }
        for _ in 0..<500 where !invoked { await Task.yield() }
        try #require(invoked)
        if mode == "edited" { model.draft = "Changed while waiting" }
        if mode == "navigated" { model.selectRoute(.conversation(second.id)) }
        await gate.release()
        await send.value
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == (mode == "unchanged" ? 1 : 0))
        if mode == "edited" { #expect(model.draft == "Changed while waiting") }
        if mode == "navigated" { #expect(model.selection == second.id) }
    }

    @Test(arguments: ["unchanged", "edited", "navigated", "cancelled", "account"])
    func directSendWaitsForDraftRestoreAndCanBeSafelyCancelled(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 2_000))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentDraftLoadCheckpoint: { id in if id == first.id { await gate.pauseOnce() } })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selectRoute(.conversation(first.id))
        await model.refreshModels()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        model.draft = "Original direct request"
        model.send()
        #expect(model.running.contains(first.id))
        if mode == "edited" { model.draft = "Changed while waiting" }
        if mode == "navigated" { model.selectRoute(.conversation(second.id)) }
        if mode == "cancelled" { model.cancel() }
        if mode == "account" { model.settings.scopeToAccount("another-account") }
        await gate.release()
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == (mode == "unchanged" ? 1 : 0))
        if mode == "edited" { #expect(model.draft == "Changed while waiting") }
        if mode == "cancelled" { #expect(model.draft == "Original direct request") }
    }

    @Test(arguments: ["direct", "button", "edited", "model"])
    func deferredSendWaitsForCatalogRefreshAndRechecksInput(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 2_000))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let loadGate = StartupQuotaScanGate(), catalogGate = StartupCatalogGate(), probe = StartupSendProbe()
        defer { Task { await loadGate.release(); await catalogGate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentDraftLoadCheckpoint: { id in if id == first.id { await loadGate.pauseOnce() } })
        await model.registry.register(StartupGatedCatalogProvider(probe: probe, gate: catalogGate))
        await model.bootstrap()
        model.selectRoute(.conversation(first.id))
        await model.refreshModels(forceRefresh: true)
        for _ in 0..<500 where model.selectedModel == nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.selectedModel != nil)
        for _ in 0..<500 where !(await loadGate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await loadGate.entered)
        model.draft = "Send after the catalog refresh"
        await catalogGate.arm()
        let refresh = Task { await model.refreshModels(forceRefresh: true) }
        for _ in 0..<500 where !(await catalogGate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await catalogGate.entered)
        var invoked = false
        let send = Task {
            invoked = true
            if mode == "direct" { model.send() } else { await model.sendButtonTapped() }
        }
        for _ in 0..<500 where !invoked { await Task.yield() }
        try #require(invoked)
        await loadGate.release()
        if mode == "edited" { model.draft = "Changed during refresh" }
        if mode == "model", let index = model.conversations.firstIndex(where: { $0.id == first.id }) {
            model.conversations[index].modelID = "different-model"
        }
        #expect(await probe.requests.isEmpty)
        await catalogGate.release()
        await refresh.value
        await send.value
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.count == (["edited", "model"].contains(mode) ? 0 : 1))
        if mode == "edited" { #expect(model.draft == "Changed during refresh") }
    }

    @Test func attachmentAddedDuringDraftRestoreIsNotOverwrittenBeforeDirectSend() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model",
            updatedAt: Date(timeIntervalSince1970: 2_000))
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await conversations.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let gate = StartupQuotaScanGate(), probe = StartupSendProbe()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentDraftLoadCheckpoint: { id in if id == first.id { await gate.pauseOnce() } })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selectRoute(.conversation(first.id))
        await model.refreshModels()
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let bytes = Data("Newly added while restoring".utf8)
        let storage = AttachmentStore(rootURL: root.appending(path: "attachments"))
        let attachment = try await storage.ingest(data: bytes, filename: "new.txt", declaredMIMEType: "text/plain")
        model.pendingAttachments = [attachment]
        model.draft = "Send the new attachment"
        model.send()
        #expect(model.running.contains(first.id))
        await gate.release()
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        let saved = try #require(try await conversations.conversation(id: first.id))
        let user = try #require(saved.messages.first(where: { $0.role == .user && $0.text == "Send the new attachment" }))
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
    }

    @Test func restoredAttachmentCanBeSentOnceAndTransfersItsClaim() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await first.refreshModels()
        let bytes = Data("The recovered document".utf8), source = root.appending(path: "document.txt")
        try bytes.write(to: source)
        first.importAttachments([source])
        for _ in 0..<500 where first.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let attachment = try #require(first.pendingAttachments.first)

        let probe = StartupSendProbe(), reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        await reopened.registry.register(StartupAttachmentProvider(probe: probe))
        await reopened.refreshModels()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        try #require(reopened.pendingAttachments.map(\.id) == [attachment.id])
        reopened.draft = "Send the recovered attachment"
        reopened.send()
        for _ in 0..<500 where reopened.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        let saved = try #require(try await store.conversation(id: conversation.id))
        let user = try #require(saved.messages.first(where: { $0.role == .user && $0.text == "Send the recovered attachment" }))
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.draftUploads(owner: .init(accountID: "local", conversationID: conversation.id)).isEmpty)
        #expect(try await index.isReferenced(blobID: attachment.id, owner: .init(conversationID: conversation.id, messageID: user.id)))
    }

    @Test func attachmentDraftsDoNotCrossAccountsAndReturnWhenSwitchingBack() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Private account attachment".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let id = try #require(model.pendingAttachments.first?.id)
        model.settings.scopeToAccount("another-account")
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.isEmpty)
        model.settings.clearAccountScope()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.pendingAttachments.map(\.id) == [id])
    }

    @Test func selectingAConversationRecoversOnlyItsOwnPendingAttachment() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let goodOwner = AttachmentDraftOwner(accountID: "local", conversationID: UUID())
        let badOwner = AttachmentDraftOwner(accountID: "local", conversationID: UUID())
        let goodID = UUID(), badID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: goodID); AttachmentLifecycle.finishDraftSend(messageID: badID) }
        let good = try await lifecycle.stage(data: Data("healthy".utf8), filename: "good.txt", declaredMIMEType: "text/plain")
        let bad = try await lifecycle.stage(data: Data("original".utf8), filename: "bad.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(bad, owner: badOwner)
        try await lifecycle.claimDraft(good, owner: goodOwner)
        try await lifecycle.prepareDraftSend([bad], owner: badOwner, messageID: badID)
        try await lifecycle.prepareDraftSend([good], owner: goodOwner, messageID: goodID)
        let goodConversation = Conversation(id: goodOwner.conversationID, title: "Good", messages: [
            ChatMessage(id: goodID, role: .user, text: "good", attachments: [good.metadata]),
        ])
        let badConversation = Conversation(id: badOwner.conversationID, title: "Bad", messages: [
            ChatMessage(id: badID, role: .user, text: "bad", attachments: [bad.metadata]),
        ])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        for conversation in [badConversation, goodConversation] {
            try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        model.selection = nil
        let blob = root.appending(path: "attachments").appending(path: String(bad.metadata.id.prefix(2)))
            .appending(path: bad.metadata.id)
        try Data("tampered".utf8).write(to: blob)
        AttachmentLifecycle.finishDraftSend(messageID: goodID)
        AttachmentLifecycle.finishDraftSend(messageID: badID)
        model.errorMessage = nil
        model.selection = goodConversation.id
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        for _ in 0..<500 {
            if try await index.draftUpload(token: good.id) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await index.draftUpload(token: good.id) == nil)
        #expect(try await index.draftUpload(token: bad.id)?.sendingMessageID == badID)
        #expect(model.errorMessage == nil)
        #expect(try await index.isReferenced(blobID: good.metadata.id,
            owner: .init(conversationID: goodConversation.id, messageID: goodID)))
    }

    @Test func startupAdoptsHealthyAttachmentsEvenWhenAnotherBlobIsCorrupt() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let files = AttachmentStore(rootURL: root.appending(path: "attachments"))
        let badBytes = Data("original".utf8), goodBytes = Data("healthy".utf8)
        let bad = try await files.ingest(data: badBytes, filename: "bad.txt", declaredMIMEType: "text/plain")
        let good = try await files.ingest(data: goodBytes, filename: "good.txt", declaredMIMEType: "text/plain")
        let message = ChatMessage(role: .user, text: "Existing attachments", attachments: [bad, good])
        let conversation = Conversation(title: "Existing", messages: [message])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let badBlob = root.appending(path: "attachments").appending(path: String(bad.id.prefix(2))).appending(path: bad.id)
        try Data("tampered".utf8).write(to: badBlob)

        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentReferenceOwner(conversationID: conversation.id, messageID: message.id)
        #expect(model.errorMessage == AttachmentStoreError.corrupt(bad.id).localizedDescription)
        #expect(try await !index.isReferenced(blobID: bad.id, owner: owner))
        #expect(try await index.isReferenced(blobID: good.id, owner: owner))
        #expect(try Data(contentsOf: badBlob) == Data("tampered".utf8))
        #expect(try await files.data(for: good) == goodBytes)

        try badBytes.write(to: badBlob)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        #expect(try await index.isReferenced(blobID: bad.id, owner: owner))
        #expect(try await index.isReferenced(blobID: good.id, owner: owner))
        #expect(try await files.data(for: bad) == badBytes)
    }

    @Test func attachmentCorruptedAfterImportKeepsTheUnsentDraftUntilRepair() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let probe = StartupSendProbe(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        await model.refreshModels()
        let source = root.appending(path: "document.txt"), bytes = Data("valid document".utf8)
        try bytes.write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        let blob = root.appending(path: "attachments").appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
        try Data("corrupt bytes!".utf8).write(to: blob)
        model.draft = "Keep the whole draft"
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.isEmpty)
        #expect(model.errorMessage != nil)
        #expect(model.draft == "Keep the whole draft")
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        let savedBeforeRepair = try #require(try await store.conversation(id: conversation.id))
        #expect(!savedBeforeRepair.messages.contains { $0.role == .user && $0.text == "Keep the whole draft" })
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let drafts = try await index.draftUploads(owner: .init(accountID: "local", conversationID: conversation.id))
        #expect(drafts.count == 1 && drafts.first?.sendingMessageID == nil)

        try bytes.write(to: blob)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.count == 1)
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.filter { $0.role == .user && $0.text == "Keep the whole draft" }.count == 1)
    }

    @Test func corruptRestoredAttachmentBlocksSendingUntilStorageIsRepaired() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await first.refreshModels()
        let source = root.appending(path: "document.txt"), bytes = Data("valid document".utf8)
        try bytes.write(to: source)
        first.importAttachments([source])
        for _ in 0..<500 where first.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(first.pendingAttachments.first)
        let blob = root.appending(path: "attachments").appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
        try Data("corrupt bytes!".utf8).write(to: blob, options: .atomic)
        let probe = StartupSendProbe(), reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        await reopened.registry.register(StartupAttachmentProvider(probe: probe))
        await reopened.refreshModels()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.errorMessage != nil)
        #expect(reopened.pendingAttachments.map(\.id) == [metadata.id])
        #expect(reopened.invalidDraftAttachmentIDs == [metadata.id])
        reopened.draft = "Must not send without the attachment"
        reopened.send()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.draftUploads(owner: .init(accountID: "local", conversationID: conversation.id)).count == 1)
        try bytes.write(to: blob, options: .atomic)
        reopened.send()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.map(\.id) == [metadata.id])
        reopened.send()
        for _ in 0..<500 where reopened.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.requests.count == 1)
    }

    @Test func removingAnUnreadableDraftAttachmentKeepsTheOtherAttachmentSendable() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Attachment draft", providerID: "quota-document", modelID: "document-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        await first.refreshModels()
        let goodURL = root.appending(path: "good.txt"), badURL = root.appending(path: "bad.txt")
        let goodBytes = Data("Keep this document".utf8)
        try goodBytes.write(to: goodURL)
        try Data("Unreadable document".utf8).write(to: badURL)
        first.importAttachments([goodURL, badURL])
        for _ in 0..<500 where first.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let good = try #require(first.pendingAttachments.first(where: { $0.filename == "good.txt" }))
        let bad = try #require(first.pendingAttachments.first(where: { $0.filename == "bad.txt" }))
        let blob = root.appending(path: "attachments").appending(path: String(bad.id.prefix(2))).appending(path: bad.id)
        try Data("corrupt".utf8).write(to: blob, options: .atomic)
        let probe = StartupSendProbe(), reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        await reopened.registry.register(StartupAttachmentProvider(probe: probe))
        await reopened.refreshModels()
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Set(reopened.pendingAttachments.map(\.id)) == [good.id, bad.id])
        #expect(reopened.invalidDraftAttachmentIDs == [bad.id])
        reopened.removePendingAttachment(id: bad.id)
        for _ in 0..<500 where reopened.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reopened.pendingAttachments.map(\.id) == [good.id])
        #expect(reopened.invalidDraftAttachmentIDs.isEmpty)
        reopened.draft = "Send the remaining document"
        reopened.send()
        for _ in 0..<500 where reopened.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await probe.requests
        #expect(requests.count == 1)
        let saved = try #require(try await store.conversation(id: conversation.id))
        let user = try #require(saved.messages.first(where: { $0.role == .user && $0.text == "Send the remaining document" }))
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [goodBytes])
    }

    @Test func deletingConversationClearsQueuedDraftBeforeLaterConversationSave() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await conversations.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await conversations.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.conversation(first.id))

        let lockURL = root.appending(path: ".composer-drafts.lock")
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        try #require(descriptor >= 0)
        defer { Darwin.close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)
        defer { flock(descriptor, LOCK_UN) }
        model.draft = "A queued draft for the deleted conversation"
        model.deleteConversation(id: first.id)
        try #require(model.selection == second.id)
        model.draft = "A later draft for the remaining conversation"
        flock(descriptor, LOCK_UN)

        let reopened = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        for _ in 0..<500 {
            if try await reopened.draft(for: second.id, accountID: "local") == "A later draft for the remaining conversation" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await reopened.draft(for: second.id, accountID: "local") == "A later draft for the remaining conversation")
        #expect(try await reopened.draft(for: first.id, accountID: "local").isEmpty)
    }

    @Test func replyTargetSurvivesReopeningTheSameConversation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let message = ChatMessage(role: .user, text: "A message to reply to")
        let conversation = Conversation(title: "Conversation", providerID: "quota-document",
            modelID: "document-model", messages: [message])
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        try #require(first.selection == conversation.id)
        first.beginReply(to: message.id)
        first.draft = "Text with a reply target"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        for _ in 0..<500 {
            if try await drafts.draft(for: conversation.id, accountID: "local") == "Text with a reply target" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.draft(for: conversation.id, accountID: "local") == "Text with a reply target")

        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        #expect(reopened.selection == conversation.id)
        #expect(reopened.draft == "Text with a reply target")
        #expect(reopened.replyingToMessageID == message.id)
    }

    @Test func restoredReplyOutsideTheLatestPageHasAVisiblePreview() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let messages = (0..<110).map { ChatMessage(role: .user, text: "Message \($0)") }
        let conversation = Conversation(title: "Long conversation", providerID: "quota-document",
            modelID: "document-model", messages: messages)
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save(ComposerDraft(text: "Reply to an earlier message", replyToMessageID: messages[0].id),
            for: conversation.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.draft == "Reply to an earlier message",
            "bootstrap error: \(model.errorMessage ?? "none"), account: \(model.settings.accountScope ?? "local"), selection: \(String(describing: model.selection))")
        #expect(model.replyingToMessageID == messages[0].id)
        #expect(model.restoredReplyPreview?.id == messages[0].id)
        #expect(model.restoredReplyPreview?.text == messages[0].text)
    }

    @Test func missingReplyTargetIsClearedWithoutLosingDraftText() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let conversation = Conversation(title: "Conversation", providerID: "quota-document", modelID: "document-model")
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save(ComposerDraft(text: "Keep this text", replyToMessageID: UUID()), for: conversation.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.draft == "Keep this text")
        #expect(model.replyingToMessageID == nil)
        for _ in 0..<500 {
            if try await drafts.snapshot(for: conversation.id, accountID: "local").replyToMessageID == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await drafts.snapshot(for: conversation.id, accountID: "local") == ComposerDraft(text: "Keep this text"))
    }

    @Test func replyWithoutTextCanBeRestoredAndCancelled() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let message = ChatMessage(role: .user, text: "Original")
        let conversation = Conversation(title: "Conversation", providerID: "quota-document",
            modelID: "document-model", messages: [message])
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.bootstrap()
        first.beginReply(to: message.id)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        for _ in 0..<500 {
            if try await drafts.snapshot(for: conversation.id, accountID: "local").replyToMessageID == message.id { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(try await drafts.snapshot(for: conversation.id, accountID: "local").replyToMessageID == message.id)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        #expect(reopened.draft.isEmpty)
        #expect(reopened.replyingToMessageID == message.id)
        reopened.cancelReply()
        for _ in 0..<500 {
            if try await drafts.snapshot(for: conversation.id, accountID: "local").replyToMessageID == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await drafts.snapshot(for: conversation.id, accountID: "local") == ComposerDraft())
    }

    @Test func replyTargetsRemainWithTheirOwnConversationsDuringNavigation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let firstMessage = ChatMessage(role: .user, text: "First message")
        let secondMessage = ChatMessage(role: .user, text: "Second message")
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model", messages: [firstMessage])
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model", messages: [secondMessage])
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await conversations.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.conversation(first.id))
        model.draft = "First draft"
        model.beginReply(to: firstMessage.id)
        model.selectRoute(.conversation(second.id))
        for _ in 0..<500 where !model.draft.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.draft.isEmpty)
        model.draft = "Second draft"
        model.beginReply(to: secondMessage.id)
        model.selectRoute(.conversation(first.id))
        for _ in 0..<500 where model.draft != "First draft" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "First draft")
        #expect(model.replyingToMessageID == firstMessage.id)
        model.selectRoute(.conversation(second.id))
        for _ in 0..<500 where model.draft != "Second draft" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Second draft")
        #expect(model.replyingToMessageID == secondMessage.id)
    }

    @Test func replyToUnsavedVisibleMessageSurvivesNavigation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        let conversations = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversations.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await conversations.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.conversation(first.id))
        await model.loadLatestMessages(for: first.id)
        for _ in 0..<500 where model.loadingMessageHistory.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        await model.loadLatestMessages(for: first.id)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == first.id }))
        let unsaved = ChatMessage(role: .assistant, text: "A visible response in progress")
        model.conversations[index].messages.append(unsaved)
        model.draft = "Reply in progress"
        model.beginReply(to: unsaved.id)
        #expect(model.replyingToMessageID == unsaved.id)
        model.selectRoute(.conversation(second.id))
        for _ in 0..<500 where !model.draft.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.draft.isEmpty)
        #expect(model.conversations.first(where: { $0.id == first.id })?.messages.contains(where: { $0.id == unsaved.id }) == true)
        model.selectRoute(.conversation(first.id))
        #expect(model.replyingToMessageID == unsaved.id)
        for _ in 0..<500 where model.draft != "Reply in progress" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Reply in progress")
        #expect(model.conversations.first(where: { $0.id == first.id })?.messages.contains(where: { $0.id == unsaved.id }) == true)
        #expect(model.replyingToMessageID == unsaved.id)
    }

    @Test func failedSendRestoresTheOriginalDraftAfterNavigation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let message = ChatMessage(role: .user, text: "Earlier")
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model", messages: [message])
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selectRoute(.conversation(first.id))
        await model.refreshModels()
        let source = root.appending(path: "draft.txt")
        try Data("Keep the unsent file".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Original unsent text"
        model.beginReply(to: message.id)
        fault.arm()
        model.send()
        model.selectRoute(.conversation(second.id))
        model.draft = "Second conversation draft"
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Second conversation draft")
        #expect(model.pendingAttachments.isEmpty && model.replyingToMessageID == nil)
        model.selectRoute(.conversation(first.id))
        for _ in 0..<500 where model.draft != "Original unsent text" { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.draft == "Original unsent text")
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        #expect(model.replyingToMessageID == message.id)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().map(\.metadata.id) == [metadata.id])
        let saved = try #require(try await store.conversation(id: first.id))
        #expect(!saved.messages.contains(where: { $0.text == "Original unsent text" }))
    }

    @Test func recoveringAnotherConversationDoesNotConsumeTheVisibleDraftUpload() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let first = Conversation(title: "First", providerID: "quota-document", modelID: "document-model")
        let second = Conversation(title: "Second", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(first, replacingLoadedMessageIDs: [], historyComplete: true)
        try await store.upsert(second, replacingLoadedMessageIDs: [], historyComplete: true)
        let quotaFault = StartupQuotaFault(), attachmentFault = StartupAttachmentFault(), gate = StartupRetryGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try quotaFault.inject($0) }, attachmentFaultInjector: { try attachmentFault.inject($0) },
            quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = first.id
        await model.refreshModels()
        let source = root.appending(path: "shared.txt")
        try Data("Shared between drafts".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let firstToken = try #require(try await references.uploads().first?.token)
        model.draft = "First message"
        attachmentFault.setFailing(true)
        quotaFault.failCommitAfterReservation(times: 2)
        model.send()
        for _ in 0..<500 where model.running.contains(first.id) { try await Task.sleep(for: .milliseconds(10)) }
        let response = try #require(model.selectedConversation?.messages.last(where: { $0.role == .assistant }))
        model.selection = second.id
        await model.refreshModels()
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let tokens = try await references.uploads().map(\.token)
        let secondToken = try #require(tokens.first(where: { $0 != firstToken }))
        #expect(tokens.count == 2)
        attachmentFault.setFailing(false)
        await gate.open()
        for _ in 0..<500 {
            if try await store.conversation(id: first.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.uploads().map(\.token) == [secondToken])
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        model.selection = first.id
        #expect(model.pendingAttachments.isEmpty)
        model.selection = second.id
        model.removePendingAttachment(id: metadata.id)
        for _ in 0..<500 {
            if try await references.uploads().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.uploads().isEmpty)
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
    }

    @Test func pendingSendDoesNotConsumeSameAttachmentFromNewDraft() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let quotaFault = StartupQuotaFault(), attachmentFault = StartupAttachmentFault(), gate = StartupRetryGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try quotaFault.inject($0) }, attachmentFaultInjector: { try attachmentFault.inject($0) },
            quotaReconciliationTick: { await gate.wait() })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: StartupSendProbe()))
        model.selection = conversation.id
        await model.refreshModels()
        let source = root.appending(path: "document.txt")
        try Data("Both drafts need these bytes".utf8).write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let originalToken = try #require(try await references.uploads().first?.token)
        attachmentFault.setFailing(true)
        quotaFault.failCommitAfterReservation(times: 2)
        model.draft = "First message"
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let firstUser = try #require(model.selectedConversation?.messages.first(where: { $0.role == .user && $0.text == "First message" }))
        let response = try #require(model.selectedConversation?.messages.last(where: { $0.role == .assistant }))
        #expect(response.deliveryStatus == .failed)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let tokens = try await references.uploads().filter { $0.metadata.id == metadata.id }.map(\.token)
        #expect(tokens.count == 2)
        let draftToken = try #require(tokens.first(where: { $0 != originalToken }))
        attachmentFault.setFailing(false)
        await gate.open()
        for _ in 0..<500 {
            if try await store.conversation(id: conversation.id)?.messages.first(where: { $0.id == response.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.uploads().map(\.token) == [draftToken])
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        for _ in 0..<500 {
            model.deleteMessage(id: firstUser.id)
            if model.selectedConversation?.messages.contains(where: { $0.id == firstUser.id }) == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for _ in 0..<500 {
            if try await references.referenceCount(blobID: metadata.id) == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.referenceCount(blobID: metadata.id) == 0)
        #expect(try await references.uploads().map(\.token) == [draftToken])
        let attachmentStore = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await attachmentStore.data(for: metadata) == Data("Both drafts need these bytes".utf8))
    }

    @Test func directSendCommitsItsStagedAttachmentAfterRecoveredQuotaCommit() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let conversation = Conversation(title: "Existing", providerID: "quota-document", modelID: "document-model")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let fault = StartupQuotaFault(), probe = StartupSendProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        await model.registry.register(StartupAttachmentProvider(probe: probe))
        model.selection = conversation.id
        await model.refreshModels()
        model.errorMessage = nil
        let bytes = Data("Attachment survives the recovered save".utf8)
        let source = root.appending(path: "document.txt")
        try bytes.write(to: source)
        model.importAttachments([source])
        for _ in 0..<500 where model.isImportingAttachments { try await Task.sleep(for: .milliseconds(10)) }
        let metadata = try #require(model.pendingAttachments.first)
        model.draft = "Read this"
        fault.arm(.afterCommitPersist)
        model.send()
        for _ in 0..<500 where model.running.contains(conversation.id) { try await Task.sleep(for: .milliseconds(10)) }
        let stored = try #require(try await store.conversation(id: conversation.id))
        let user = try #require(stored.messages.first(where: { $0.role == .user && $0.text == "Read this" }))
        #expect(model.errorMessage == nil)
        #expect(await probe.requests.count == 1)
        let response = try #require(stored.messages.last(where: { $0.role == .assistant }))
        #expect(user.attachments.map(\.id) == [metadata.id])
        #expect(response.deliveryStatus == .succeeded && response.text == "Document received")
        let requests = await probe.requests
        #expect(requests.count == 1)
        #expect(requests.first?.attachmentsByMessageID[user.id]?.map(\.data) == [bytes])
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        #expect(model.pendingAttachments.isEmpty && model.draft.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func recoveredPreRenameQuotaCommitReturnsTheSingleCompletedOperation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault(), probe = StartupOperationProbe()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger)
        fault.failCommitAfterReservation(times: 1)
        let result = try await writer.perform(scope: "conversation", key: "fixture", data: Data("payload".utf8),
            returnAfterRecoveredCommit: true) {
            try await probe.run()
            return "saved"
        }
        #expect(result == "saved")
        #expect(await probe.calls == 1)
        #expect(try await ledger.currentUsage().reservationCount == 0)
        #expect(try await ledger.currentRecord(scope: "conversation", key: "fixture")?.byteCount == 7)
    }

    @Test func recoveredCommitPolicyDoesNotHideAnOperationFailure() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger), probe = StartupOperationProbe()
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "conversation", key: "fixture", data: Data("payload".utf8),
                returnAfterRecoveredCommit: true) {
                try await probe.run(failing: true)
                return "must not be returned"
            }
        }
        #expect(await probe.calls == 1)
        #expect(try await ledger.currentUsage().reservationCount == 0)
        #expect(try await ledger.currentRecord(scope: "conversation", key: "fixture") == nil)
    }

    @Test func batchQuotaReservationFailureReleasesEveryOwnedTokenBeforeWriting() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault(), probe = StartupOperationProbe()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger)
        let entries = [AppQuotaBatchEntry(scope: "agent-image-blob", key: "a", byteCount: 10),
                       AppQuotaBatchEntry(scope: "agent-image-blob", key: "b", byteCount: 20)]
        fault.arm(.afterReservationPersist)
        await #expect(throws: (any Error).self) {
            _ = try await writer.performBatch(entries: entries) { try await probe.run(); return true }
        }
        #expect(await probe.calls == 0)
        let usage = try await ledger.currentUsage()
        #expect(usage.reservationCount == 0 && usage.committedBytes == 0 && usage.projectedBytes == 0)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentUsage().reservationCount == 0)
    }

    @Test func partialBatchWriteRemainsChargedUntilAuthoritativeScan() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let entries = [AppQuotaBatchEntry(scope: "agent-image-blob", key: "a", byteCount: 10),
                       AppQuotaBatchEntry(scope: "agent-image-blob", key: "b", byteCount: 20)]
        let destination = root.appending(path: "written")
        await #expect(throws: (any Error).self) {
            _ = try await writer.performBatch(entries: entries) { () async throws -> Bool in
                try Data(repeating: 1, count: 10).write(to: destination)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let usage = try await ledger.currentUsage()
        #expect(usage.committedBytes == 30 && usage.reservationCount == 0)
        let actual = try #require(try await ledger.currentRecord(scope: "agent-image-blob", key: "a"))
        _ = try await writer.reconcile([actual])
        #expect(try await ledger.currentUsage().committedBytes == 10)
        #expect(try await ledger.currentRecord(scope: "agent-image-blob", key: "b") == nil)
    }

    @Test func failedBatchReservationReleaseRetriesWithoutAnotherScan() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault(), gate = StartupQuotaScanGate(), probe = StartupOperationProbe()
        let ledger = try StorageQuotaLedger.live(dataRoot: root,
            configuration: .init(totalBytes: 15), faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger, retryTick: { await gate.pauseOnce() })
        let entries = [AppQuotaBatchEntry(scope: "agent-image-blob", key: "a", byteCount: 10),
                       AppQuotaBatchEntry(scope: "agent-image-blob", key: "b", byteCount: 10)]
        fault.failCommitAfterReservation(times: 1)
        await #expect(throws: StorageQuotaError.self) {
            _ = try await writer.performBatch(entries: entries) { try await probe.run(); return true }
        }
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); Issue.record("Release retry did not start"); return }
        #expect(await probe.calls == 0)
        #expect(try await ledger.currentUsage().reservationCount == 1)
        await gate.release()
        for _ in 0..<250 {
            if try await ledger.currentUsage().reservationCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let usage = try await ledger.currentUsage()
        #expect(usage.reservationCount == 0 && usage.committedBytes == 0 && usage.projectedBytes == 0)
    }

    @Test func overlappingQuotaBatchesSerializeInStableOrder() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger), gate = StartupQuotaScanGate(), probe = StartupOperationProbe()
        let a = AppQuotaBatchEntry(scope: "agent-image-blob", key: "a", byteCount: 10)
        let b = AppQuotaBatchEntry(scope: "agent-image-blob", key: "b", byteCount: 20)
        let first = Task { try await writer.performBatch(entries: [a, b]) { await gate.pauseOnce(); return "first" } }
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); Issue.record("First batch did not start"); return }
        let second = Task { try await writer.performBatch(entries: [b, a]) { try await probe.run(); return "second" } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await probe.calls == 0)
        await gate.release()
        #expect(try await first.value == "first")
        #expect(try await second.value == "second")
        #expect(await probe.calls == 1)
        let usage = try await ledger.currentUsage()
        #expect(usage.committedBytes == 30 && usage.reservationCount == 0)
        #expect(try await ledger.currentRecord(scope: a.scope, key: a.key)?.generation == 2)
        #expect(try await ledger.currentRecord(scope: b.scope, key: b.key)?.generation == 2)
    }

    @Test func quotaScanUsesTheSameConversationIdentityAsWrites() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let id = try #require(UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890"))
        let conversation = Conversation(id: id, title: "Existing")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let reservation = try await ledger.reserve(.init(scope: "conversation", key: id.uuidString,
            byteCount: 10, generation: 20))
        _ = try await ledger.commit(reservation.id)
        await model.reconcileQuota()
        let scanned = try await ledger.currentRecord(scope: "conversation", key: id.uuidString)
        #expect(scanned?.generation == 20)
        #expect(try await ledger.currentRecord(scope: "conversation", key: id.uuidString.lowercased()) == nil)
    }

    @Test func quotaScanAccountsForBothLegacyAndScopedComposerFiles() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json")), id = UUID()
        try await drafts.save("Older draft", for: id)
        try await drafts.save("Account draft", for: id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.reconcileQuota()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        for name in ["composer-drafts.json", "composer-drafts-v2.json"] {
            let bytes = try Data(contentsOf: root.appending(path: name)).count
            let record = try #require(try await ledger.currentRecord(scope: "state", key: name))
            #expect(record.byteCount == Int64(bytes))
        }
    }

    @Test func capturedDraftAttachmentRequiresQuotaBeforeStaging() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let bytes = Data("clipboard attachment".utf8)
        let ledgerFile = root.appending(path: "quota/storage-quota-v1.json")
        try Data("invalid quota ledger".utf8).write(to: ledgerFile)
        await #expect(throws: (any Error).self) {
            try await model.stageCapturedAttachment(data: bytes, filename: "paste.txt", declaredMIMEType: "text/plain")
        }
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await store.inventory().active.isEmpty)
        try FileManager.default.removeItem(at: ledgerFile)
        let staged = try await model.stageCapturedAttachment(data: bytes, filename: "paste.txt", declaredMIMEType: "text/plain")
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: staged.metadata.id))
        #expect(record.byteCount == bytes.count)
        #expect(try await store.inventory().active == [staged.metadata.id: Int64(bytes.count)])
    }

    @Test func selectedFileAttachmentRequiresQuotaBeforeStaging() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let bytes = Data("selected attachment".utf8)
        let source = root.appending(path: " selected.txt ")
        try bytes.write(to: source)
        let ledgerFile = root.appending(path: "quota/storage-quota-v1.json")
        try Data("invalid quota ledger".utf8).write(to: ledgerFile)
        await #expect(throws: (any Error).self) { try await model.stageAttachment(fileURL: source) }
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await store.inventory().active.isEmpty)
        try FileManager.default.removeItem(at: ledgerFile)
        let staged = try await model.stageAttachment(fileURL: source, declaredMIMEType: "text/plain")
        #expect(staged.metadata.filename == " selected.txt ")
        #expect(staged.metadata.mimeType == "text/plain")
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: staged.metadata.id))
        #expect(record.byteCount == bytes.count)
        #expect(try await store.inventory().active == [staged.metadata.id: Int64(bytes.count)])
    }

    @Test func selectedAttachmentUsesCapturedBytesWhenSourceChangesAfterReservation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source.txt")
        let original = Data("original bytes".utf8), replacement = Data("replacement bytes".utf8)
        try original.write(to: source)
        let prepared = try PreparedAgentPublicationFile(bytes: original, filename: source.lastPathComponent)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { point in
            if point == .afterReservationPersist { try replacement.write(to: source) }
        })
        let staged = try await model.stageAttachment(fileURL: source)
        #expect(try Data(contentsOf: source) == replacement)
        #expect(staged.metadata.id == prepared.digest)
        #expect(staged.metadata.byteCount == Int64(original.count))
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "attachment-blob", key: prepared.digest)?.byteCount == Int64(original.count))
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await store.inventory().active == [prepared.digest: Int64(original.count)])
    }

    @Test(arguments: ["symlink", "fifo", "oversize"])
    func selectedAttachmentRejectsUnsafeOrOversizeSource(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let source = root.appending(path: "source.txt")
        if mode == "symlink" {
            let target = root.appending(path: "target.txt")
            try Data("target".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
        } else if mode == "fifo" {
            try #require(mkfifo(source.path, 0o600) == 0)
        } else {
            try Data().write(to: source)
            let handle = try FileHandle(forWritingTo: source)
            try handle.truncate(atOffset: 25 * 1_024 * 1_024 + 1)
            try handle.close()
        }
        await #expect(throws: (any Error).self) { try await model.stageAttachment(fileURL: source) }
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        #expect(try await store.inventory().active.isEmpty)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentUsage().recordCount == 0)
    }

    @Test func selectedAttachmentAcceptsEightMiB() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let source = root.appending(path: "exact.bin")
        try Data(repeating: 0x5a, count: 8 * 1_024 * 1_024).write(to: source)
        let staged = try await model.stageAttachment(fileURL: source)
        #expect(staged.metadata.byteCount == 8 * 1_024 * 1_024)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "attachment-blob", key: staged.metadata.id)?.byteCount == 8 * 1_024 * 1_024)
    }

    @Test(arguments: [("ordinary.txt", 9), ("recording.mp4", 26), ("recording.bin", 26)])
    func selectedAttachmentSupportsTheDocumentedFormatLimits(sample: (String, Int)) async throws {
        let (filename, mebibytes) = sample
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let source = root.appending(path: filename)
        try Data().write(to: source)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(mebibytes * 1_024 * 1_024))
        try handle.close()
        let staged = try await model.stageAttachment(fileURL: source,
            declaredMIMEType: filename.hasSuffix(".bin") ? "video/mp4" : nil)
        #expect(staged.metadata.byteCount == Int64(mebibytes * 1_024 * 1_024))
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "attachment-blob", key: staged.metadata.id)?.byteCount == staged.metadata.byteCount)
    }

    @Test func liveQuotaKeepsStateLimitButAllowsLargerBlobRecords() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let size: Int64 = 9 * 1_024 * 1_024
        await #expect(throws: StorageQuotaError.recordTooLarge(limit: 8 * 1_024 * 1_024, requested: size)) {
            _ = try await ledger.reserve(.init(scope: "state", key: "large", byteCount: size, generation: 1))
        }
        let reservation = try await ledger.reserve(.init(scope: "attachment-blob", key: "large", byteCount: size, generation: 1))
        _ = try await ledger.commit(reservation.id)
        #expect(try await ledger.currentUsage().committedBytes == size)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentRecord(scope: "attachment-blob", key: "large")?.byteCount == size)
    }

    @Test(arguments: ["download", "selected"])
    func channelAttachmentRequiresQuotaBeforeStaging(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let bytes = Data("channel file".utf8), source = root.appending(path: "channel.txt")
        try bytes.write(to: source)
        let ledgerFile = root.appending(path: "quota/storage-quota-v1.json")
        try Data("invalid quota ledger".utf8).write(to: ledgerFile)
        func stage() async throws -> ChannelAttachment {
            if mode == "selected" { return try await model.stageChannelAttachment(fileURL: source) }
            return try await model.stageChannelAttachment(data: bytes, filename: "channel.txt", declaredMIMEType: "text/plain")
        }
        await #expect(throws: (any Error).self) { try await stage() }
        let store = AttachmentStore(rootURL: root.appending(path: "channel-attachments"))
        #expect(try await store.inventory().active.isEmpty)
        try FileManager.default.removeItem(at: ledgerFile)
        let result = try await stage()
        #expect(result.byteCount == Int64(bytes.count))
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "channel-attachment-blob", key: result.blobID)?.byteCount == Int64(bytes.count))
        #expect(try await store.inventory().active == [result.blobID: Int64(bytes.count)])
    }

    @Test func selectedChannelAttachmentUsesCapturedBytesAfterSourceReplacement() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "channel.txt")
        let bytes = Data("original channel bytes".utf8), replacement = Data("different bytes".utf8)
        try bytes.write(to: source)
        let expected = try PreparedAgentPublicationFile(bytes: bytes, filename: source.lastPathComponent)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { point in
            if point == .afterReservationPersist { try replacement.write(to: source) }
        })
        let result = try await model.stageChannelAttachment(fileURL: source)
        #expect(result.blobID == expected.digest)
        #expect(result.byteCount == Int64(bytes.count))
        #expect(try Data(contentsOf: source) == replacement)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "channel-attachment-blob", key: expected.digest)?.byteCount == Int64(bytes.count))
    }

    @Test(arguments: ["download", "selected"])
    func channelAttachmentPreservesTheTwentyFiveMiBTransportLimit(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let size = Int(AttachmentLimits.regularBytes) + 1
        if mode == "download" {
            let bytes = Data(repeating: 0, count: size)
            await #expect(throws: (any Error).self) {
                try await model.stageChannelAttachment(data: bytes, filename: "video.mp4", declaredMIMEType: "video/mp4")
            }
        } else {
            let source = root.appending(path: "video.mp4")
            try Data().write(to: source)
            let handle = try FileHandle(forWritingTo: source)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
            await #expect(throws: (any Error).self) { try await model.stageChannelAttachment(fileURL: source) }
        }
        let store = AttachmentStore(rootURL: root.appending(path: "channel-attachments"))
        #expect(try await store.inventory().active.isEmpty)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentUsage().recordCount == 0)
    }

    @Test func liveBlobLimitStillEnforcesTheSharedTotalAndReopens() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let config = StorageQuotaConfiguration(perRecordBytes: 5, totalBytes: 25, perBlobBytes: 20)
        let ledger = try StorageQuotaLedger.live(dataRoot: root, configuration: config)
        let blob = try await ledger.reserve(.init(scope: "attachment-blob", key: "one", byteCount: 20, generation: 1))
        _ = try await ledger.commit(blob.id)
        let state = try await ledger.reserve(.init(scope: "state", key: "one", byteCount: 5, generation: 1))
        _ = try await ledger.commit(state.id)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 25, projected: 26)) {
            _ = try await ledger.reserve(.init(scope: "channel-attachment-blob", key: "two", byteCount: 1, generation: 1))
        }
        await #expect(throws: StorageQuotaError.recordTooLarge(limit: 5, requested: 6)) {
            _ = try await ledger.reserve(.init(scope: "state", key: "two", byteCount: 6, generation: 1))
        }
        let reopened = try StorageQuotaLedger.live(dataRoot: root, configuration: config)
        #expect(try await reopened.currentUsage().committedBytes == 25)
    }

    @Test func liveDefaultBlobBoundaryAndUnknownScopeRemainBounded() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let limit = AttachmentLimits.videoBytes
        let blob = try await ledger.reserve(.init(scope: "attachment-blob", key: "video", byteCount: limit, generation: 1))
        _ = try await ledger.commit(blob.id)
        await #expect(throws: StorageQuotaError.recordTooLarge(limit: limit, requested: limit + 1)) {
            _ = try await ledger.reserve(.init(scope: "attachment-blob", key: "too-large", byteCount: limit + 1, generation: 1))
        }
        await #expect(throws: StorageQuotaError.recordTooLarge(limit: 8 * 1_024 * 1_024, requested: 9 * 1_024 * 1_024)) {
            _ = try await ledger.reserve(.init(scope: "attachment-blob-forged", key: "state", byteCount: 9 * 1_024 * 1_024, generation: 1))
        }
        for index in 0..<7 {
            let state = try await ledger.reserve(.init(scope: "state", key: "\(index)", byteCount: 8 * 1_024 * 1_024, generation: 1))
            _ = try await ledger.commit(state.id)
        }
        #expect(try await ledger.currentUsage().committedBytes == 256 * 1_024 * 1_024)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 256 * 1_024 * 1_024, projected: 256 * 1_024 * 1_024 + 1)) {
            _ = try await ledger.reserve(.init(scope: "attachment-blob", key: "extra", byteCount: 1, generation: 1))
        }
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentRecord(scope: "attachment-blob", key: "video")?.byteCount == limit)
    }

    @Test func declaredVideoCannotBypassPublicationFormatLimit() throws {
        let bytes = Data(repeating: 0, count: 25 * 1_024 * 1_024 + 1)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "plain.txt", declaredMIMEType: "video/mp4")
        #expect(throws: AttachmentStoreError.tooLarge(filename: "plain.txt", limitBytes: AttachmentLimits.regularBytes)) {
            _ = try AttachmentStore.publicationMetadata(for: prepared, createdAt: Date())
        }
    }

    @Test func userSelectedAgentImageRequiresQuotaAndRecordsItsActualBytes() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let source = root.appending(path: "selected.png")
        try bytes.write(to: source)
        let ledgerFile = root.appending(path: "quota/storage-quota-v1.json")
        try Data("invalid quota ledger".utf8).write(to: ledgerFile)
        await #expect(throws: (any Error).self) { try await model.importAgentMessageImages([source]) }
        let store = AgentImageStore(rootURL: root.appending(path: "agent-message-images"))
        #expect(try await store.storageInventory().active.isEmpty)
        try FileManager.default.removeItem(at: ledgerFile)
        let first = try #require(try await model.importAgentMessageImages([source]).first)
        let second = try #require(try await model.importAgentMessageImages([source]).first)
        #expect(first.id == second.id)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let record = try #require(try await ledger.currentRecord(scope: "agent-image-blob", key: first.id))
        #expect(record.byteCount == bytes.count)
        #expect(try await store.storageInventory().active == [first.id: Int64(bytes.count)])

        let otherBitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let otherBytes = try #require(otherBitmap.representation(using: .png, properties: [:]))
        #expect(otherBytes != bytes)
        let otherSource = root.appending(path: "other.png")
        try otherBytes.write(to: otherSource)
        let targetUsage = Int64(256 * 1_024 * 1_024 - otherBytes.count + 1)
        var remaining = targetUsage - (try await ledger.currentUsage().committedBytes)
        var index = 0
        while remaining > 0 {
            let size = min(remaining, Int64(8 * 1_024 * 1_024))
            let token = try await ledger.reserve(.init(scope: "fixture", key: "filled-\(index)", byteCount: size, generation: 1))
            _ = try await ledger.commit(token.id)
            remaining -= size
            index += 1
        }
        do {
            _ = try await model.importAgentMessageImages([otherSource])
            Issue.record("An image exceeding the total quota was imported")
        } catch StorageQuotaError.totalExceeded { }
        #expect(try await store.storageInventory().active == [first.id: Int64(bytes.count)])
    }

    @Test(arguments: ["attachments", "agent-message-images"])
    func quotaScanChargesActiveAndQuarantinedCopies(directory: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let id = String(repeating: "a", count: 64)
        let active = root.appending(path: "\(directory)/aa", directoryHint: .isDirectory)
        let quarantine = root.appending(path: "\(directory)/quarantine/aa", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
        try Data("same bytes".utf8).write(to: active.appending(path: id))
        try Data("same bytes".utf8).write(to: quarantine.appending(path: id))
        await model.reconcileQuota()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let activeScope = directory == "attachments" ? "attachment-blob" : "agent-image-blob"
        let quarantinedScope = directory == "attachments" ? "quarantined-attachment-blob" : "quarantined-agent-image-blob"
        #expect(try await ledger.currentRecord(scope: activeScope, key: id)?.byteCount == 10)
        #expect(try await ledger.currentRecord(scope: quarantinedScope, key: id)?.byteCount == 10)
    }

    @Test(arguments: [false, true])
    func failedBlobOperationKeepsItsQuotaUntilAuthoritativeScan(writesBytes: Bool) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let bytes = Data("partial file".utf8), file = root.appending(path: "partial")
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "attachment-blob", key: "fixture", data: bytes,
                accountForPartialFailure: true) { () async throws -> Bool in
                if writesBytes { try bytes.write(to: file) }
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: "fixture"))
        #expect(record.byteCount == bytes.count)
        #expect(FileManager.default.fileExists(atPath: file.path) == writesBytes)
        let scanned: [StorageQuotaRecord] = writesBytes ? [record] : []
        _ = try await writer.reconcile(scanned)
        let reconciled = try await ledger.currentRecord(scope: "attachment-blob", key: "fixture")
        #expect((reconciled != nil) == writesBytes)
    }

    @Test func failedBlobAndFailedQuotaCommitKeepTheReservationUntilRetry() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault()
        let retryGate = StartupRetryGate()
        defer { Task { await retryGate.open() } }
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger, retryTick: { await retryGate.wait() })
        let bytes = Data("partial blob".utf8), file = root.appending(path: "partial")
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "attachment-blob", key: "fixture", data: bytes,
                accountForPartialFailure: true) { () async throws -> Bool in
                try bytes.write(to: file)
                fault.arm()
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let pending = try await ledger.currentUsage()
        #expect(pending.reservationCount == 1)
        #expect(pending.projectedBytes == bytes.count)
        let fence = try await writer.beginReconciliationScan()
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: "fixture"))
        #expect(record.byteCount == bytes.count)
        _ = try await writer.reconcile([record], fence: fence)
        #expect(try await ledger.currentUsage().reservationCount == 0)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func projectedAttachmentStaysAccountedWhenItsIndexReportsFailure() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("actual projected attachment".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "projection.txt")
        let metadata = AttachmentMetadata(id: prepared.digest, filename: prepared.filename,
            mimeType: "text/plain", byteCount: Int64(bytes.count), kind: .document)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root, faultInjector: { point in
            if point == .afterCommitDatabase { throw CocoaError(.fileWriteUnknown) }
        })
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "attachment-blob", key: prepared.digest, data: bytes,
                accountForPartialFailure: true) {
                try await lifecycle.addReference(metadata, data: bytes, owner: owner)
            }
        }
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        #expect(try await lifecycle.usage().activeBytes == Int64(bytes.count))
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: prepared.digest))
        #expect(record.byteCount == Int64(bytes.count))
    }

    @Test func stagedAttachmentStaysAccountedWhenItsUploadIndexFails() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("partial staged attachment".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root, faultInjector: { point in
            if point == .afterBlobWriteBeforeUploadIndex { throw CocoaError(.fileWriteUnknown) }
        })
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "attachment-blob", key: prepared.digest, data: bytes,
                accountForPartialFailure: true) {
                try await lifecycle.stage(data: bytes, filename: prepared.filename, declaredMIMEType: "text/plain")
            }
        }
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        let record = try #require(try await ledger.currentRecord(scope: "attachment-blob", key: prepared.digest))
        #expect(record.byteCount == Int64(bytes.count))
    }

    @Test func restagingQuarantinedBytesDoesNotCreateAnUnchargedSecondCopy() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("quarantined draft".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let first = try await writer.perform(scope: "attachment-blob", key: prepared.digest, data: bytes,
            accountForPartialFailure: true) { try await lifecycle.stage(prepared: prepared) }
        try await lifecycle.abort(first)
        let second = try await writer.perform(scope: "attachment-blob", key: prepared.digest, data: bytes,
            accountForPartialFailure: true) { try await lifecycle.stage(prepared: prepared) }
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        let inventory = try await store.inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        #expect(inventory.quarantined[prepared.digest] == nil)
        let usage = try await ledger.currentUsage()
        #expect(usage.committedBytes == Int64(bytes.count))
        try await lifecycle.abort(second)
        let afterAbort = try await store.inventory()
        #expect(afterAbort.active[prepared.digest] == nil)
        #expect(afterAbort.quarantined[prepared.digest] == Int64(bytes.count))
    }

    @Test func restagingDoesNotRestoreCorruptedQuarantinedBytes() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("valid data".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        let quarantine = root.appending(path: "attachments/quarantine/\(prepared.digest.prefix(2))/\(prepared.digest)")
        let corrupted = Data(repeating: 0x7a, count: bytes.count)
        try corrupted.write(to: quarantine)
        await #expect(throws: (any Error).self) { try await lifecycle.stage(prepared: prepared) }
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        let inventory = try await store.inventory()
        #expect(inventory.active[prepared.digest] == nil)
        #expect(inventory.quarantined[prepared.digest] == Int64(bytes.count))
        #expect(try Data(contentsOf: quarantine) == corrupted)
    }

    @Test(arguments: ["symlink", "dangling", "hardlink", "fifo", "directory"])
    func restagingRejectsUnsafeQuarantineFile(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("protected target".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        let quarantine = root.appending(path: "attachments/quarantine/\(prepared.digest.prefix(2))/\(prepared.digest)")
        try FileManager.default.removeItem(at: quarantine)
        let target = root.appending(path: "target")
        try bytes.write(to: target)
        if mode == "symlink" {
            try FileManager.default.createSymbolicLink(at: quarantine, withDestinationURL: target)
        } else if mode == "dangling" {
            try FileManager.default.createSymbolicLink(at: quarantine, withDestinationURL: root.appending(path: "missing"))
        } else if mode == "hardlink" {
            try FileManager.default.linkItem(at: target, to: quarantine)
        } else if mode == "fifo" {
            try #require(mkfifo(quarantine.path, 0o600) == 0)
        } else {
            try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false)
        }
        await #expect(throws: (any Error).self) { try await lifecycle.stage(prepared: prepared) }
        #expect(try Data(contentsOf: target) == bytes)
        let active = root.appending(path: "attachments/\(prepared.digest.prefix(2))/\(prepared.digest)")
        #expect(!FileManager.default.fileExists(atPath: active.path))
    }

    @Test func reusedQuarantineSurvivesAnotherStagedUploadBeingAborted() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("shared resumed draft".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let old = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(old)
        let first = try await lifecycle.stage(prepared: prepared)
        let second = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(second, to: owner)
        #expect(try await lifecycle.data(for: second.metadata, owner: owner) == bytes)
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        #expect(inventory.quarantined[prepared.digest] == nil)
    }

    @Test func successfulRestoreSchedulesAQuotaScanForItsOldQuarantineCharge() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("resume after scan".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        let gate = StartupQuotaScanGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaReconciliationTick: { await gate.pauseOnce() })
        await model.reconcileQuota()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "quarantined-attachment-blob", key: prepared.digest) != nil)
        let staged = try await model.stageCapturedAttachment(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        #expect(staged.metadata.id == prepared.digest)
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); Issue.record("Reconciliation retry was not scheduled"); return }
        #expect(try await ledger.currentRecord(scope: "attachment-blob", key: prepared.digest) != nil)
        #expect(try await ledger.currentRecord(scope: "quarantined-attachment-blob", key: prepared.digest) == nil)
        await gate.release()
        for _ in 0..<250 {
            if try await ledger.currentRecord(scope: "quarantined-attachment-blob", key: prepared.digest) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await ledger.currentRecord(scope: "quarantined-attachment-blob", key: prepared.digest) == nil)
        #expect(try await ledger.currentUsage().committedBytes == Int64(bytes.count))
    }

    @Test func restagingAnAccountedQuarantinedAttachmentAtFullQuotaReusesItsBytes() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("already counted draft".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let initial = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(initial)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reconcileQuota()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "quarantined-attachment-blob", key: prepared.digest)?.byteCount == Int64(bytes.count))
        var remaining = Int64(256 * 1_024 * 1_024) - (try await ledger.currentUsage().committedBytes)
        var index = 0
        while remaining > 0 {
            let size = min(remaining, Int64(8 * 1_024 * 1_024))
            let reservation = try await ledger.reserve(.init(scope: "fixture", key: "fill-\(index)", byteCount: size, generation: 1))
            _ = try await ledger.commit(reservation.id)
            remaining -= size
            index += 1
        }
        let restaged = try await model.stageCapturedAttachment(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        #expect(restaged.metadata.id == prepared.digest)
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        #expect(inventory.quarantined[prepared.digest] == nil)
        #expect(try await ledger.currentUsage().projectedBytes <= 256 * 1_024 * 1_024)
    }

    @Test func corruptQuarantineAtFullQuotaRemainsChargedWhenTransferFails() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("protected draft".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let initial = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(initial)
        let gate = StartupQuotaScanGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaReconciliationTick: { await gate.pauseOnce() })
        await model.reconcileQuota()
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        var remaining = Int64(256 * 1_024 * 1_024) - (try await ledger.currentUsage().committedBytes)
        var index = 0
        while remaining > 0 {
            let size = min(remaining, Int64(8 * 1_024 * 1_024))
            let reservation = try await ledger.reserve(.init(scope: "fixture", key: "fill-\(index)", byteCount: size, generation: 1))
            _ = try await ledger.commit(reservation.id)
            remaining -= size
            index += 1
        }
        let quarantine = root.appending(path: "attachments/quarantine/\(prepared.digest.prefix(2))/\(prepared.digest)")
        let corrupt = Data(repeating: 0x7a, count: bytes.count)
        try corrupt.write(to: quarantine)
        await #expect(throws: (any Error).self) {
            try await model.stageCapturedAttachment(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        }
        #expect(try Data(contentsOf: quarantine) == corrupt)
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == nil)
        #expect(inventory.quarantined[prepared.digest] == Int64(bytes.count))
        #expect(try await ledger.currentUsage().projectedBytes == 256 * 1_024 * 1_024)
        await gate.release()
    }

    @Test(arguments: ["captured", "projection"])
    func otherAttachmentEntrancesReuseTheQuarantinedCopy(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("shared bytes".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        if mode == "captured" {
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            let second = try await model.stageCapturedAttachment(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
            #expect(second.metadata.id == prepared.digest)
        } else {
            let ledger = try StorageQuotaLedger.live(dataRoot: root)
            let writer = AppQuotaWriter(ledger: ledger)
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            try await writer.perform(scope: "attachment-blob", key: prepared.digest, data: bytes,
                accountForPartialFailure: true) {
                try await lifecycle.addReference(first.metadata, data: bytes, owner: owner)
            }
            #expect(try await lifecycle.usage().activeBytes == Int64(bytes.count))
        }
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[prepared.digest] == Int64(bytes.count))
        #expect(inventory.quarantined[prepared.digest] == nil)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await ledger.currentRecord(scope: "attachment-blob", key: prepared.digest)?.byteCount == Int64(bytes.count))
    }

    @Test(arguments: [false, true])
    func restagingExistingDuplicatesVerifiesBothBeforeRemovingQuarantine(corruptActive: Bool) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("duplicate bytes".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "draft.txt")
        let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        _ = try await store.ingest(prepared: prepared, createdAt: Date())
        let active = root.appending(path: "attachments/\(prepared.digest.prefix(2))/\(prepared.digest)")
        let quarantine = root.appending(path: "attachments/quarantine/\(prepared.digest.prefix(2))/\(prepared.digest)")
        if corruptActive { try Data(repeating: 0x61, count: bytes.count).write(to: active) }
        if corruptActive {
            await #expect(throws: (any Error).self) { try await lifecycle.stage(prepared: prepared) }
            #expect(try Data(contentsOf: quarantine) == bytes)
        } else {
            _ = try await lifecycle.stage(prepared: prepared)
            #expect(!FileManager.default.fileExists(atPath: quarantine.path))
            #expect(try Data(contentsOf: active) == bytes)
        }
    }

    @Test func partialFailurePolicyDoesNotRunOrChargeWhenReservationFails() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root,
            configuration: .init(perRecordBytes: 100, totalBytes: 1))
        let writer = AppQuotaWriter(ledger: ledger)
        let probe = StartupOperationProbe()
        await #expect(throws: (any Error).self) {
            try await writer.perform(scope: "attachment-blob", key: "fixture", data: Data("too big".utf8),
                accountForPartialFailure: true) { try await probe.run(failing: false) }
        }
        #expect(await probe.calls == 0)
        let usage = try await ledger.currentUsage()
        #expect(usage.committedBytes == 0 && usage.reservationCount == 0)
    }

    @Test func failedQuotaReconciliationDoesNotAdvanceTheWritersGeneration() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger)
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data("one".utf8)) { true }
        fault.arm()
        let replacement = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: 5, generation: 20)
        await #expect(throws: (any Error).self) { _ = try await writer.reconcile([replacement]) }
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data("two".utf8)) { true }
        #expect(await ledger.record(scope: "state", key: "settings.json")?.generation == 2)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await reopened.record(scope: "state", key: "settings.json")?.generation == 2)
    }

    @Test func exhaustedQuotaGenerationFailsWithoutRunningTheWrite() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let probe = StartupOperationProbe()
        let last = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: 1, generation: .max)
        _ = try await writer.reconcile([last])
        await #expect(throws: StorageQuotaError.generationExhausted) {
            _ = try await writer.perform(scope: "state", key: "settings.json", data: Data("next".utf8)) {
                try await probe.run()
            }
        }
        #expect(await probe.calls == 0)
        #expect(await ledger.record(scope: last.scope, key: last.key) == last)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await reopened.record(scope: last.scope, key: last.key) == last)
    }

    @Test func durableReconciliationIsObservedEvenWhenItsReceiptFails() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger)
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data("one".utf8)) { true }
        let replacement = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: 5, generation: 20)
        fault.arm(.afterReconcilePersist)
        await #expect(throws: (any Error).self) { _ = try await writer.reconcile([replacement]) }
        #expect(await ledger.record(scope: replacement.scope, key: replacement.key) == replacement)
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data("two".utf8)) { true }
        #expect(await ledger.record(scope: replacement.scope, key: replacement.key)?.generation == 21)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await reopened.record(scope: replacement.scope, key: replacement.key)?.generation == 21)
    }

    @Test(arguments: [1, 2])
    func aWrittenRecordRemainsAccountedWhenQuotaCommitFailsBeforeRename(failures: Int) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault()
        let retryGate = StartupRetryGate()
        defer { Task { await retryGate.open() } }
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger, retryTick: { await retryGate.wait() })
        let destination = root.appending(path: "actual-settings.json")
        let bytes = Data("persisted settings".utf8)
        await #expect(throws: (any Error).self) {
            _ = try await writer.perform(scope: "state", key: "settings.json", data: bytes) {
                try bytes.write(to: destination)
                fault.arm(times: failures)
                return true
            }
        }
        #expect(try Data(contentsOf: destination) == bytes)
        let liveUsage = await ledger.usage()
        #expect(liveUsage.reservationCount == (failures == 1 ? 0 : 1))
        #expect(liveUsage.committedBytes == (failures == 1 ? Int64(bytes.count) : 0))
        #expect(liveUsage.projectedBytes == Int64(bytes.count))
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await reopened.usage() == liveUsage)
        let actual = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: Int64(bytes.count), generation: 1)
        let reconciled = try await writer.reconcile([actual])
        #expect(reconciled.reservationCount == 0)
        #expect(reconciled.committedBytes == Int64(bytes.count))
        #expect(await ledger.record(scope: actual.scope, key: actual.key) == actual)
    }

    @Test func completedWriteRetriesItsRetainedQuotaWithoutAnotherScan() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = StartupQuotaFault()
        let gate = StartupQuotaScanGate()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger, retryTick: { await gate.pauseOnce() })
        let bytes = Data("persisted settings".utf8)
        let destination = root.appending(path: "actual-settings.json")
        await #expect(throws: (any Error).self) {
            _ = try await writer.perform(scope: "state", key: "settings.json", data: bytes) {
                try bytes.write(to: destination)
                fault.arm(times: 2)
                return true
            }
        }
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); Issue.record("Retry did not reach its checkpoint"); return }
        #expect(try await ledger.currentUsage().reservationCount == 1)
        await gate.release()
        for _ in 0..<250 {
            if try await ledger.currentUsage().reservationCount == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let usage = try await ledger.currentUsage()
        #expect(usage.reservationCount == 0 && usage.committedBytes == Int64(bytes.count))
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentRecord(scope: "state", key: "settings.json")?.byteCount == Int64(bytes.count))
        #expect(try Data(contentsOf: destination) == bytes)
    }

    @Test func quotaScanRetriesAfterAnotherWriterReleasesItsReservation() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let pending = try await ledger.reserve(.init(scope: "fixture", key: "pending", byteCount: 7, generation: 1))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaReconciliationTick: { try await Task.sleep(for: .milliseconds(20)) })
        await model.reconcileQuota()
        #expect(model.quotaUsage?.reservationCount == 1)
        try await ledger.release(pending.id)
        for _ in 0..<250 where model.quotaUsage?.reservationCount != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.quotaUsage?.reservationCount == 0)
        #expect(model.errorMessage == nil)
        let reopened = try StorageQuotaLedger.live(dataRoot: root)
        #expect(try await reopened.currentUsage().reservationCount == 0)
    }

    @Test(arguments: ["complete", "cancel"])
    func quotaScanSerializesWithAnotherLifecycleQuarantiningAnAttachment(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = StartupQuotaScanGate()
        let probe = AttachmentScanOperationProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaScanCheckpoint: { await gate.pauseOnce() })
        let staged = try await model.stageCapturedAttachment(data: Data("draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        let other = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let scan = Task { await model.reconcileQuota() }
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { scan.cancel(); await gate.release(); Issue.record("Scan did not reach its checkpoint"); return }
        let removal = Task {
            await probe.markStarted()
            try await other.abort(staged)
            await probe.markFinished()
        }
        for _ in 0..<250 where !(await probe.started) { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await probe.started)
        #expect(!(await probe.finished))
        if mode == "cancel" { scan.cancel() }
        await gate.release()
        await scan.value
        try await removal.value
        #expect(await probe.finished)
        let inventory = try await AttachmentStore(rootURL: root.appending(path: "attachments")).inventory()
        #expect(inventory.active[staged.metadata.id] == nil)
        #expect(inventory.quarantined[staged.metadata.id] == staged.metadata.byteCount)
    }

    @Test(arguments: ["concurrent", "cancel"])
    func quotaScanCannotOverwriteNewWritesOrContinueAfterCancellation(mode: String) async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = StartupQuotaScanGate()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaReconciliationTick: { try await Task.sleep(for: .seconds(60)) },
            quotaScanCheckpoint: { await gate.pauseOnce() })
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let scan = Task { await model.reconcileQuota() }
        for _ in 0..<250 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { scan.cancel(); await gate.release(); Issue.record("Scan did not reach its checkpoint"); return }
        let bytes = Data("{\"newSetting\":true}".utf8)
        let record = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: Int64(bytes.count), generation: 7)
        let reservation = try await ledger.reserve(record)
        try bytes.write(to: root.appending(path: "settings.json"), options: .atomic)
        _ = try await ledger.commit(reservation.id)
        let before = try await ledger.currentUsage()
        if mode == "cancel" { scan.cancel() }
        await gate.release()
        await scan.value
        #expect(try await ledger.currentUsage() == before)
        #expect(try await ledger.currentRecord(scope: record.scope, key: record.key) == record)
        #expect(model.errorMessage == nil)
        if mode == "concurrent" {
            await model.reconcileQuota()
            #expect(try await ledger.currentRecord(scope: record.scope, key: record.key) == record)
            #expect(model.quotaUsage != nil)
        }
    }

    @Test func attachmentQuotaHookEnforcesRecordAndAppLimits() throws {
        let empty = AttachmentStorageUsage(activeBytes: 0, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 0)
        #expect(throws: Never.self) { try AppModel.checkAttachmentQuota(usage: empty, requested: 200 * 1_024 * 1_024) }
        #expect(throws: StorageQuotaError.self) { try AppModel.checkAttachmentQuota(usage: empty, requested: 200 * 1_024 * 1_024 + 1) }
        let nearlyFull = AttachmentStorageUsage(activeBytes: 255 * 1_024 * 1_024, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 1)
        #expect(throws: StorageQuotaError.self) { try AppModel.checkAttachmentQuota(usage: nearlyFull, requested: 2 * 1_024 * 1_024) }
    }

    @Test func persistenceRecoveryReportSurfacesAsBannerAndDiagnosticsAreBounded() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let original = Data("not a database and must survive".utf8)
        try original.write(to: root.appending(path: "conversations.sqlite3"))
        let context = try AppStartupContext.isolated(root: root)
        let model = AppModel(startupContext: context, bootstrapImmediately: false)
        await model.refreshPersistenceRecoveryStatus()
        let report = try #require(model.persistenceRecoveryReport)
        #expect(report.kind == .freshDatabase)
        #expect(model.startupBanner == report.summary)
        let quarantine = URL(fileURLWithPath: try #require(report.quarantineDirectory)).appending(path: "conversations.sqlite3")
        #expect(try Data(contentsOf: quarantine) == original)
        #expect(model.rootDiagnostics(limit: 100).count <= 100)
        #expect(model.rootDiagnostics().count <= 4_096)
    }

    @Test func rootResilienceFencesStaleGenerationQueuesReloadAndSingleFlightsRetry() async throws {
        let resilience = WorkspaceRootResilience()
        let first = resilience.begin()
        resilience.invalidate()
        resilience.fail(CocoaError(.fileReadUnknown), ticket: first)
        #expect(resilience.connection.failureCount == 0)
        let accountTicket = resilience.begin(accountGeneration: 7)
        resilience.updateAccountGeneration(8)
        #expect(!resilience.succeed(ticket: accountTicket))
        resilience.queueReload()
        let current = resilience.begin(accountGeneration: 8)
        #expect(resilience.succeed(ticket: current))
        #expect(resilience.connection.phase == .connected)

        let probe = StartupOperationProbe()
        resilience.retry { _ in try? await probe.run() }
        resilience.retry { _ in try? await probe.run() }
        for _ in 0..<100 where await probe.calls == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await probe.calls == 1)
    }
}
