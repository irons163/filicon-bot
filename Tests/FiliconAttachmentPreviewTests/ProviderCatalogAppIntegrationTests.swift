import Foundation
import AppKit
import Testing
@testable import Filicon
import FiliconDomain
import FiliconAppServices
import FiliconPersistence
import FiliconProviderKit
import FiliconSettings
import CustomDump

private actor UsageAttributionGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var didEnter = false
    func wait() async {
        didEnter = true
        await withCheckedContinuation { value in
            if isOpen { value.resume() } else { continuation = value }
        }
    }
    func release() { isOpen = true; continuation?.resume(); continuation = nil }
}

private struct UsageAttributionProvider: AIProvider {
    let gate: UsageAttributionGate
    let fails: Bool
    var descriptor: ProviderDescriptor {
        .init(id: "fake", displayName: "Usage fixture", requiresAPIKey: false, supportsToolCalling: false)
    }
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.usage(.init(inputTokens: 11, outputTokens: 4,
                    cacheReadTokens: 3, cacheWriteTokens: 2, costMicros: 250)))
                continuation.yield(.textDelta("USAGE_RECEIVED"))
                await gate.wait()
                if fails { continuation.finish(throwing: ProviderError.transport("Fixture failure after usage")) }
                else { continuation.yield(.completed(.stop)); continuation.finish() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor ProviderRequestProbe {
    private var requests: [InferenceRequest] = []
    func append(_ request: InferenceRequest) { requests.append(request) }
    func values() -> [InferenceRequest] { requests }
}

private actor AppCatalogProvider: AIProvider, DynamicModelCatalogProviding {
    nonisolated let descriptor: ProviderDescriptor
    private let snapshot: ProviderModelCatalogSnapshot
    nonisolated private let requestProbe: ProviderRequestProbe?
    private var forcedRefreshes = 0
    private let catalogGate: UsageAttributionGate?

    init(
        id: ProviderID,
        snapshot: ProviderModelCatalogSnapshot,
        requestProbe: ProviderRequestProbe? = nil,
        catalogGate: UsageAttributionGate? = nil,
        attachmentInput: ProviderAttachmentInput? = nil
    ) {
        descriptor = .init(id: id, displayName: "Catalog test", requiresAPIKey: false, attachmentInput: attachmentInput)
        self.snapshot = snapshot
        self.requestProbe = requestProbe
        self.catalogGate = catalogGate
    }

    func models() async throws -> [AIModel] { snapshot.models }

    func modelCatalog(forceRefresh: Bool) async -> ProviderModelCatalogSnapshot {
        if forceRefresh { forcedRefreshes += 1 }
        await catalogGate?.wait()
        return snapshot
    }

    nonisolated func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        let probe = requestProbe
        return AsyncThrowingStream { continuation in
            Task {
                await probe?.append(request)
                continuation.yield(.responseStarted(id: "catalog-test"))
                continuation.finish(throwing: ProviderError.transport("intentional test failure"))
            }
        }
    }

    func forceRefreshCount() -> Int { forcedRefreshes }
}

@MainActor private func waitUntil(
    attempts: Int = 400,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

@Suite("Provider catalog app integration", EnglishUITrait())
struct ProviderCatalogAppIntegrationTests {
    @Test(.timeLimit(.minutes(1))) @MainActor func inactiveChatGPTAccountUsesInlineRecoveryWithoutCatalogAlert() async throws {
        let root = TestScratch.directory.appending(path: "FiliconInactivePlan-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let providerID = ProviderID(rawValue: "chatgpt-plan-" + String(repeating: "a", count: 64))
        let conversation = Conversation(providerID: providerID, modelID: "test-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.bootstrap()
        app.selection = conversation.id
        await app.refreshModels(forceRefresh: true)

        #expect(app.chatGPTPlanAccountIsUnavailable(for: providerID))
        #expect(app.selectedConversationConfigurationError == "Switch to or reconnect this conversation’s ChatGPT account in Settings.")
        #expect(app.modelCatalogError == nil)
        #expect(app.errorMessage == nil)
        #expect(app.selectedConversation?.providerID == providerID)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func protectedProviderKeyPreservesChatAndPDFUntilRecovery() async throws {
        let root = TestScratch.directory.appending(path: "filicon-catalog-keychain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = "com.filicon.test.protected-provider.\(UUID())"
        let identity = ["-s", service, "-a", "openai:default"]
        func security(_ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        let added = try security(["add-generic-password"] + identity + ["-w", "synthetic-provider-key", "-T", "/usr/bin/security"])
        try #require(added == 0)
        defer { _ = try? security(["delete-generic-password"] + identity) }
        let credentials = KeychainCredentialStore(service: service)
        let reference = CredentialRef(providerID: "openai")
        await #expect(throws: CredentialStoreError.authorizationRequired) {
            _ = try await credentials.providerAPIKey(for: reference)
        }
        let protected = OpenAIProvider(credential: { try await credentials.providerAPIKey(for: reference) })
        let fallback = await protected.modelCatalog(forceRefresh: true)
        let model = try #require(fallback.models.first { $0.capabilities.inputModalities.contains(.document) })
        let conversation = Conversation(providerID: "openai", modelID: model.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await app.bootstrap()
        app.selection = conversation.id
        await app.refreshModels(forceRefresh: true)
        #expect(app.availableModels.contains(where: { $0.id == model.id }))
        #expect(app.modelCatalogSource == .builtInFallback)
        #expect(app.modelCatalogStatusLabel.contains("Allow Keychain Access"))
        #expect(app.modelCatalogError == CredentialStoreError.authorizationRequired.localizedDescription)
        #expect(app.errorMessage == nil && !app.isLoadingModels)
        #expect(app.selectedProviderCredentialIssue == .keychainPermissionRequired)
        #expect(try await app.checkProviderModelList("openai") == .credentialIssue(.keychainPermissionRequired))
        await #expect(throws: CredentialStoreError.authorizationRequired) {
            let request = InferenceRequest(conversationID: conversation.id, modelID: model.id, messages: [])
            for try await _ in protected.stream(request) {}
        }

        let pdfText = NSTextView(frame: NSRect(x: 0, y: 0, width: 260, height: 100))
        pdfText.string = "Synthetic credential recovery fixture"
        let bytes = pdfText.dataWithPDF(inside: pdfText.bounds)
        let file = root.appending(path: "draft-fixture.pdf")
        try bytes.write(to: file)
        app.draft = "Read the attached PDF."
        app.importAttachments([file])
        try #require(await waitUntil {
            !app.isImportingAttachments(in: conversation.id) && app.pendingAttachments.count == 1
        })
        let draftAttachments = app.pendingAttachments
        await app.sendButtonTapped()
        app.send()
        #expect(app.draft == "Read the attached PDF.")
        #expect(app.pendingAttachments == draftAttachments)
        #expect(app.selectedConversation?.messages.isEmpty == true)
        #expect(try await store.conversation(id: conversation.id)?.messages.isEmpty == true)

        let probe = ProviderRequestProbe()
        await app.registry.register(AppCatalogProvider(id: "openai", snapshot: .init(models: [model], source: .dynamic),
                                                       requestProbe: probe))
        await app.refreshModels(forceRefresh: true)
        #expect(app.selectedProviderCredentialIssue == nil)
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 1 })
        let request = try #require(await probe.values().first)
        #expect(request.messages.last(where: { $0.role == .user })?.text == "Read the attached PDF.")
        #expect(request.attachmentsByMessageID.values.flatMap { $0 }.map(\.data) == [bytes])
        #expect(await waitUntil { !app.running.contains(conversation.id) })
    }

    @Test(arguments: [false, true]) @MainActor
    func settingsChecksTheChosenProviderAndRejectsStaleModels(isStale: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-settings-model-list-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let demo = Conversation(providerID: "fake", modelID: "fake-stream")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([demo])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.bootstrap()
        app.selection = demo.id
        await app.refreshModels()
        let originalModels = app.availableModels
        let providerID: ProviderID = "settings-catalog"
        let provider = AppCatalogProvider(id: providerID, snapshot: .init(models: [.init(id: "fixture")],
            source: .dynamic, isStale: isStale, errorDescription: isStale ? "rejected catalog" : nil))
        await app.registry.register(provider)

        #expect(try await app.checkProviderModelList(providerID) == (isStale ? .unavailable : .loaded(1)))
        #expect(await provider.forceRefreshCount() == 1)
        #expect(app.selection == demo.id)
        #expect(app.availableModels == originalModels)
        #expect(app.modelCatalogProviderID == "fake")
    }

    @Test @MainActor
    func removingAProviderKeyRetiresAnInFlightCheckAndLeavesOtherKeys() async throws {
        let root = TestScratch.directory.appending(path: "filicon-remove-provider-key-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.remove-provider-key.\(UUID())")
        let selected = CredentialRef(providerID: "settings-catalog")
        let other = CredentialRef(providerID: "other-provider")
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        let gate = UsageAttributionGate()
        let provider = AppCatalogProvider(id: selected.providerID,
            snapshot: .init(models: [.init(id: "fixture")], source: .dynamic), catalogGate: gate)
        await app.registry.register(provider)
        defer {
            Task {
                await gate.release()
                try? await credentials.remove(selected)
                try? await credentials.remove(other)
            }
        }
        try await app.saveAPIKey("synthetic-selected-key", providerID: selected.providerID)
        try await app.saveAPIKey("synthetic-other-key", providerID: other.providerID)
        let check = Task { try await app.checkProviderModelList(selected.providerID) }
        try #require(await waitUntil { await gate.didEnter })

        try await app.removeProviderAPIKey(selected.providerID)
        await gate.release()
        #expect(try await check.value == .credentialsChanged)
        await #expect(throws: ProviderError.missingCredential(selected.providerID)) {
            _ = try await credentials.providerAPIKey(for: selected)
        }
        #expect(try await credentials.providerAPIKey(for: other) == "synthetic-other-key")
        try await credentials.remove(other)
    }

    @Test @MainActor func savingKeyWhileInDemoRefreshesTheProviderOnNextSelection() async throws {
        let root = TestScratch.directory.appending(path: "filicon-catalog-key-switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let providerID: ProviderID = "credential-fixture"
        let reference = CredentialRef(providerID: providerID)
        let credentials = KeychainCredentialStore(service: "com.filicon.test.catalog-key-switch.\(UUID())")
        let available = AIModel(id: "catalog-fixture")
        let provider = AppCatalogProvider(id: providerID, snapshot: .init(models: [available], source: .dynamic))
        let demo = Conversation(providerID: "fake", modelID: "demo")
        let authenticated = Conversation(providerID: providerID, modelID: available.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([demo, authenticated])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await app.registry.register(provider)
        await app.bootstrap()
        app.selection = demo.id
        await app.refreshModels()
        try #require(app.selectedConversation?.providerID == "fake")
        let beforeSave = await provider.forceRefreshCount()

        try await app.saveAPIKey("synthetic-provider-key", providerID: providerID)
        let afterSave = await provider.forceRefreshCount()
        #expect(afterSave == beforeSave)
        app.selection = authenticated.id
        await app.refreshModels()
        #expect(app.availableModels == [available])
        let afterSwitch = await provider.forceRefreshCount()
        #expect(afterSwitch == beforeSave + 1)
        await app.refreshModels()
        let afterNextRefresh = await provider.forceRefreshCount()
        #expect(afterNextRefresh == afterSwitch)
        try await credentials.remove(reference)
    }

    @Test(arguments: [false, true]) @MainActor
    func providerSwitchPersistsAMatchingModelOnlyForTheOriginalSelection(navigateAway: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-provider-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let from = Conversation(providerID: "fake", modelID: "fake-stream")
        let other = Conversation(providerID: "fake", modelID: "fake-stream")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([from, other])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.bootstrap()
        app.selection = from.id
        await app.refreshModels()
        app.draft = "Keep this text"
        let gate = UsageAttributionGate()
        let providerID: ProviderID = "switch-fixture"
        let preferred = AIModel(id: "new-model")
        let provider = AppCatalogProvider(id: providerID, snapshot: .init(
            models: [.init(id: "old-model", isDeprecated: true), preferred], source: .dynamic), catalogGate: gate)
        await app.registry.register(provider)
        app.updateRoute(providerID: providerID)
        defer { Task { await gate.release() } }
        try #require(await waitUntil { await gate.didEnter })
        #expect(app.pendingModelProviderID == providerID)
        #expect(app.selectedConversationConfigurationError != nil)
        #expect(app.selectedConversation?.providerID == from.providerID)
        app.send()
        #expect(app.draft == "Keep this text")
        #expect(app.selectedConversation?.messages.isEmpty == true)
        #expect(try await store.conversation(id: from.id)?.modelID == from.modelID)

        if navigateAway { app.selection = other.id }
        await gate.release()
        if navigateAway {
            await app.refreshModels()
            #expect(app.selectedConversation?.id == other.id)
            #expect(app.selectedConversation?.providerID == other.providerID)
            #expect(app.conversations.first(where: { $0.id == from.id })?.providerID == from.providerID)
            #expect(try await store.conversation(id: from.id)?.providerID == from.providerID)
        } else {
            try #require(await waitUntil {
                let saved = try? await store.conversation(id: from.id)
                return saved?.providerID == providerID && saved?.modelID == preferred.id
            })
            #expect(app.selectedConversation?.providerID == providerID)
            #expect(app.selectedModel?.id == preferred.id)
            #expect(app.draft == "Keep this text")
            #expect(app.selectedConversationConfigurationError == nil)
        }
    }

    enum NewConversationModelScenario: Sendable {
        case sameProvider, firstAvailable, noReplacement, unavailableCredential
    }

    @Test(arguments: [
        NewConversationModelScenario.sameProvider, .firstAvailable, .noReplacement, .unavailableCredential
    ]) @MainActor
    func newConversationsApplyTheirConfiguredModelFallback(_ scenario: NewConversationModelScenario) async throws {
        let root = TestScratch.directory.appending(path: "filicon-new-model-default-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferredProvider: ProviderID = "preferred-fixture"
        let fallbackProvider: ProviderID = "fallback-fixture"
        let original = Conversation(providerID: preferredProvider, modelID: "retired-model")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original])
        let policy: UnavailableModelFallbackPolicy
        let snapshot: ProviderModelCatalogSnapshot
        let expectedProvider: ProviderID
        let expectedModel: ModelID
        switch scenario {
        case .sameProvider:
            policy = .providerDefault
            snapshot = .init(models: [.init(id: "deprecated-model", isDeprecated: true), .init(id: "replacement")], source: .dynamic)
            expectedProvider = preferredProvider
            expectedModel = "replacement"
        case .firstAvailable:
            policy = .firstAvailable
            snapshot = .init(models: [], source: .dynamic)
            expectedProvider = fallbackProvider
            expectedModel = "alternate"
        case .noReplacement:
            policy = .none
            snapshot = .init(models: [.init(id: "replacement")], source: .dynamic)
            expectedProvider = preferredProvider
            expectedModel = original.modelID
        case .unavailableCredential:
            policy = .firstAvailable
            snapshot = .init(models: [.init(id: "replacement")], source: .builtInFallback, isStale: true,
                             errorDescription: "A test credential is unavailable.", credentialIssue: .missing)
            expectedProvider = preferredProvider
            expectedModel = original.modelID
        }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let preferred = AppCatalogProvider(id: preferredProvider, snapshot: snapshot)
        let fallback = AppCatalogProvider(id: fallbackProvider,
            snapshot: .init(models: [.init(id: "alternate")], source: .dynamic))
        await app.registry.register(preferred)
        await app.registry.register(fallback)
        await app.bootstrap()
        app.descriptors = [preferred.descriptor, fallback.descriptor]
        await app.setDefaultModel(providerID: preferredProvider, modelID: original.modelID)
        await app.setUnavailableModelFallback(policy)
        await app.refreshModels()
        #expect(app.selectedConversation?.id == original.id)
        #expect(app.selectedConversation?.modelID == original.modelID)

        app.addConversation()
        let created = try #require(app.selection)
        #expect(created != original.id)
        try #require(await waitUntil {
            guard app.modelCatalogConversationID == created, !app.isLoadingModelSelection,
                  let saved = try? await store.conversation(id: created) else { return false }
            return saved.providerID == expectedProvider && saved.modelID == expectedModel
        })
        #expect(app.selectedConversation?.providerID == expectedProvider)
        #expect(app.selectedConversation?.modelID == expectedModel)
        #expect(try await store.conversation(id: original.id)?.modelID == original.modelID)
    }

    @Test @MainActor func disablingFallbackWhileAnotherCatalogLoadsKeepsThePreferredRoute() async throws {
        let root = TestScratch.directory.appending(path: "filicon-default-model-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.bootstrap()
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let preferred = AppCatalogProvider(id: "empty-fixture", snapshot: .init(models: [], source: .dynamic))
        let gate = UsageAttributionGate()
        let alternate = AppCatalogProvider(id: "alternate-fixture",
            snapshot: .init(models: [.init(id: "alternate")], source: .dynamic), catalogGate: gate)
        await app.registry.register(preferred)
        await app.registry.register(alternate)
        app.descriptors = [preferred.descriptor, alternate.descriptor]
        await app.setDefaultModel(providerID: preferred.descriptor.id, modelID: "retired-model")
        await app.setUnavailableModelFallback(.firstAvailable)
        app.addConversation()
        let created = try #require(app.selection)
        defer { Task { await gate.release() } }
        try #require(await waitUntil { await gate.didEnter })
        await app.setUnavailableModelFallback(.none)
        await gate.release()
        try #require(await waitUntil { app.modelCatalogConversationID == created && !app.isLoadingModelSelection })
        #expect(app.selectedConversation?.providerID == preferred.descriptor.id)
        #expect(app.selectedConversation?.modelID == "retired-model")
        #expect(try await store.conversation(id: created)?.providerID == preferred.descriptor.id)
    }

    @Test @MainActor func modelChangesPreserveDraftHistoryAndResendAttachments() async throws {
        let root = TestScratch.directory.appending(path: "filicon-draft-compatibility-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let imageModel = AIModel(id: "image-model", capabilities: .init(inputModalities: [.text, .image]))
        let documentModel = AIModel(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))
        let providerID: ProviderID = "attachment-fixture"
        let conversation = Conversation(providerID: providerID, modelID: imageModel.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation])
        let probe = ProviderRequestProbe()
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.registry.register(AppCatalogProvider(id: providerID,
            snapshot: .init(models: [imageModel, documentModel], source: .dynamic), requestProbe: probe))
        await app.bootstrap()
        app.selection = conversation.id
        await app.refreshModels()
        try #require(app.selectedModel?.id == imageModel.id)
        #expect(app.selectedModelSupportsAttachments)

        func selectModel(_ modelID: ModelID) async throws {
            app.updateRoute(providerID: providerID, modelID: modelID)
            try #require(await waitUntil {
                let saved = try? await store.conversation(id: conversation.id)
                return saved?.modelID == modelID && app.selectedConversationConfigurationError == nil
            })
        }

        let pdfView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        pdfView.string = "Synthetic attachment compatibility fixture"
        let bytes = pdfView.dataWithPDF(inside: pdfView.bounds)
        let file = root.appending(path: "compatibility-fixture.pdf")
        try bytes.write(to: file)
        app.draft = "Read this PDF."
        app.importAttachments([file])
        try #require(await waitUntil {
            !app.isImportingAttachments(in: conversation.id) && app.pendingAttachments.count == 1
        })
        let draftAttachments = app.pendingAttachments
        #expect(app.incompatibleDraftAttachments == draftAttachments)
        #expect(app.pendingAttachmentSupportError?.contains(file.lastPathComponent) == true)
        await app.sendButtonTapped()
        app.send()
        #expect(app.draft == "Read this PDF.")
        #expect(app.pendingAttachments == draftAttachments)
        #expect(app.selectedConversation?.messages.isEmpty == true)
        #expect(try await store.conversation(id: conversation.id)?.messages.isEmpty == true)
        #expect(await probe.values().isEmpty)

        try await selectModel(documentModel.id)
        #expect(app.pendingAttachmentSupportError == nil)
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 1 }, "PDF send failed: \(app.errorMessage ?? "no error")")
        let request = try #require(await probe.values().first)
        #expect(request.modelID == documentModel.id)
        #expect(request.messages.last(where: { $0.role == .user })?.attachments == draftAttachments)
        #expect(request.attachmentsByMessageID.values.flatMap { $0 }.map(\.data) == [bytes])
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        let originalUser = try #require(request.messages.last(where: { $0.role == .user }))
        let failed = try #require(app.selectedConversation?.messages.last)
        try #require(failed.deliveryStatus == .failed)

        try await selectModel(imageModel.id)
        #expect(!app.selectedModelAcceptsAttachment(draftAttachments[0]))
        app.resend(messageID: failed.id)
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        #expect(await probe.values().count == 1)
        #expect(app.errorMessage?.contains("cannot be resent") == true)
        #expect(app.selectedConversation?.messages.last == failed)

        app.draft = "Continue with a general question."
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 2 }, "Follow-up send failed: \(app.errorMessage ?? "no error")")
        let followUp = try #require(await probe.values().last)
        let history = try #require(followUp.messages.first { $0.id == originalUser.id })
        #expect(followUp.modelID == imageModel.id)
        #expect(followUp.messages.last?.text == "Continue with a general question.")
        #expect(!followUp.messages.contains { $0.id == failed.id })
        #expect(history.text.hasPrefix(originalUser.text))
        #expect(history.text.contains("unavailable to the current model"))
        #expect(history.attachments.isEmpty)
        #expect(followUp.attachmentsByMessageID[originalUser.id] == nil)
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        let saved = try #require(try await store.conversation(id: conversation.id))
        let savedFailure = try #require(saved.messages.first { $0.id == failed.id })
        #expect(savedFailure.deliveryStatus == failed.deliveryStatus)
        #expect(savedFailure.deliveryError == failed.deliveryError)
        #expect(savedFailure.text == failed.text)
        let savedUser = try #require(saved.messages.first { $0.id == originalUser.id })
        #expect(savedUser.attachments == draftAttachments)
        #expect(savedUser.text == originalUser.text)

        try await selectModel(documentModel.id)
        app.resend(messageID: failed.id)
        try #require(await waitUntil { await probe.values().count == 3 }, "PDF resend failed: \(app.errorMessage ?? "no error")")
        let resent = try #require(await probe.values().last)
        #expect(resent.messages.last?.id == originalUser.id)
        #expect(resent.attachmentsByMessageID[originalUser.id]?.map(\.data) == [bytes])
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        #expect(app.selectedConversation?.messages.map(\.id) == saved.messages.map(\.id))
    }

    @Test @MainActor func documentBudgetPreservesDraftAndPrioritizesTheCurrentTurnOverHistory() async throws {
        let root = TestScratch.directory.appending(path: "filicon-document-budget-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AIModel(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))
        let providerID: ProviderID = "document-budget-fixture"
        let conversation = Conversation(providerID: providerID, modelID: model.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation])
        let probe = ProviderRequestProbe()
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.registry.register(AppCatalogProvider(id: providerID, snapshot: .init(models: [model], source: .dynamic),
            requestProbe: probe, attachmentInput: .init(kinds: [.document], maximumDocumentBytesPerRequest: 14)))
        await app.bootstrap()
        app.selection = conversation.id
        await app.refreshModels()

        let older = root.appending(path: "older.txt"), newer = root.appending(path: "newer.txt")
        let olderBytes = Data("old data".utf8), newerBytes = Data("new data".utf8)
        try olderBytes.write(to: older)
        try newerBytes.write(to: newer)
        app.draft = "Read the older file."
        app.importAttachments([older])
        try #require(await waitUntil { !app.isImportingAttachments(in: conversation.id) && app.pendingAttachments.count == 1 })
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 1 })
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        let firstRequest = try #require(await probe.values().first)
        let firstUser = try #require(firstRequest.messages.last(where: { $0.role == .user }))

        app.draft = "Read the newer file."
        app.importAttachments([older, newer])
        try #require(await waitUntil { !app.isImportingAttachments(in: conversation.id) && app.pendingAttachments.count == 2 })
        #expect(app.pendingAttachmentSupportError != nil)
        await app.sendButtonTapped()
        #expect(app.draft == "Read the newer file.")
        #expect(app.pendingAttachments.count == 2)
        #expect(await probe.values().count == 1)

        let oldDraftID = try #require(app.pendingAttachments.first { $0.filename == older.lastPathComponent }?.id)
        app.removePendingAttachment(id: oldDraftID)
        try #require(await waitUntil { app.pendingAttachments.count == 1 })
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 2 })
        let last = try #require(await probe.values().last)
        let historical = try #require(last.messages.first { $0.id == firstUser.id })
        let current = try #require(last.messages.last(where: { $0.role == .user }))
        #expect(historical.text.contains("unavailable to the current model"))
        #expect(last.attachmentsByMessageID[historical.id] == nil)
        #expect(last.attachmentsByMessageID[current.id]?.map(\.data) == [newerBytes])
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.first { $0.id == firstUser.id }?.attachments == firstUser.attachments)
    }

    @Test(arguments: [false, true])
    @MainActor func unreadableHistoricalAttachmentDoesNotBlockFollowUp(corrupt: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-historical-attachment-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let providerID: ProviderID = "attachment-fixture"
        let model = AIModel(id: "document-model", capabilities: .init(inputModalities: [.text, .document]))
        let conversation = Conversation(providerID: providerID, modelID: model.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation])
        let probe = ProviderRequestProbe()
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.registry.register(AppCatalogProvider(id: providerID, snapshot: .init(models: [model], source: .dynamic),
            requestProbe: probe))
        await app.bootstrap()
        app.selection = conversation.id
        await app.refreshModels()
        try #require(app.selectedConversationConfigurationError == nil)

        let keep = root.appending(path: "available.txt")
        let unavailable = root.appending(path: "unavailable.txt")
        let keepBytes = Data("Available historical attachment".utf8)
        let unavailableBytes = Data("Unavailable historical attachment".utf8)
        try keepBytes.write(to: keep)
        try unavailableBytes.write(to: unavailable)
        app.draft = "Read both documents."
        app.importAttachments([keep, unavailable])
        try #require(await waitUntil {
            !app.isImportingAttachments(in: conversation.id) && app.pendingAttachments.count == 2
        })
        let uploads = app.pendingAttachments
        let damaged = try #require(uploads.first { $0.filename == unavailable.lastPathComponent })
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 1 && !app.running.contains(conversation.id) })
        let firstRequest = try #require(await probe.values().first)
        let originalUser = try #require(firstRequest.messages.last)
        #expect(firstRequest.attachmentsByMessageID[originalUser.id]?.map(\.data) == [keepBytes, unavailableBytes])
        let failed = try #require(app.selectedConversation?.messages.last)
        try #require(failed.deliveryStatus == .failed)

        let blob = root.appending(path: "attachments/\(damaged.id.prefix(2))/\(damaged.id)")
        if corrupt {
            try Data(repeating: 0xa5, count: unavailableBytes.count).write(to: blob, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: blob)
        }

        app.resend(messageID: failed.id)
        try #require(await waitUntil { !app.running.contains(conversation.id) })
        #expect(await probe.values().count == 1)
        let unsuccessfulRetry = try #require(app.selectedConversation?.messages.first { $0.id == failed.id })
        #expect(unsuccessfulRetry.deliveryStatus == .failed)
        #expect(unsuccessfulRetry.deliveryError?.contains(unavailable.lastPathComponent) == true)

        app.draft = "Continue with the available context."
        await app.sendButtonTapped()
        try #require(await waitUntil { await probe.values().count == 2 && !app.running.contains(conversation.id) })
        let followUp = try #require(await probe.values().last)
        let history = try #require(followUp.messages.first { $0.id == originalUser.id })
        #expect(history.text.hasPrefix(originalUser.text))
        #expect(history.text.contains("unavailable to the current model"))
        #expect(history.attachments.map(\.filename) == [keep.lastPathComponent])
        #expect(followUp.attachmentsByMessageID[history.id]?.map(\.data) == [keepBytes])
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.first { $0.id == originalUser.id }?.attachments == uploads)
        #expect(saved.messages.first { $0.id == originalUser.id }?.text == originalUser.text)
    }

    @Test(arguments: [
        ("en", "Model default", "Maximum"), ("zh-Hant", "模型預設", "最高"),
        ("zh-Hans", "模型默认", "最高"), ("ja", "モデルのデフォルト", "最大"),
        ("ko", "모델 기본값", "최대"), ("fr", "Par défaut du modèle", "Maximum"),
        ("es", "Predeterminado del modelo", "Máximo")
    ])
    func reasoningLabelsShowModelDefaultAndMaximumInSevenLanguages(value: (String, String, String)) {
        FiliconLocalization.$languageOverride.withValue(value.0) {
            #expect(ProviderCatalogPresentation.reasoningLabel(.disabled) == value.1)
            #expect(ProviderCatalogPresentation.reasoningLabel(.max) == value.2)
        }
    }

    @Test func presentationMakesFallbackStalenessCapabilitiesAndErrorsExplicit() {
        let model = AIModel(
            id: "reasoner",
            displayName: "Reasoner",
            capabilities: .init(inputModalities: [.text, .image, .tools], reasoningEfforts: [.disabled, .high]),
            contextWindow: 128_000,
            maximumOutputTokens: 32_000,
            isDeprecated: true
        )
        let label = ProviderCatalogPresentation.modelLabel(model)
        #expect(label.contains("128K context"))
        #expect(label.contains("32K max output"))
        #expect(label.contains("image"))
        #expect(label.contains("tools"))
        #expect(label.contains("deprecated"))
        #expect(ProviderCatalogPresentation.statusLabel(
            source: .dynamic, isStale: false, error: nil
        ) == "Live provider catalog")
        #expect(ProviderCatalogPresentation.statusLabel(
            source: .builtInFallback, isStale: true, error: "offline"
        ) == "Built-in fallback — offline")
        let maximum = AIModel(id: "max-reasoner", capabilities: .init(reasoningEfforts: [.low, .max]))
        #expect(ProviderCatalogPresentation.reasoningEfforts(for: maximum) == [.disabled, .low, .max])
        #expect(ProviderCatalogPresentation.reasoningLabel(.disabled) == "Model default")
        #expect(ProviderCatalogPresentation.reasoningLabel(.max) == "Maximum")
    }

    @Test @MainActor func selectedProviderUsageUsesExactAccountAndProviderScope() {
        let root = TestScratch.directory.appending(path: "filicon-provider-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let conversation = Conversation(providerID: "openai", modelID: "gpt")
        app.conversations = [conversation]
        app.selection = conversation.id
        app.settings.accountScope = "work"
        app.settings.recordUsage(
            accountID: "work", providerID: "openai",
            increment: .init(requests: 2, inputTokens: 10, outputTokens: 5)
        )
        app.settings.recordUsage(
            accountID: "other", providerID: "openai",
            increment: .init(requests: 99, inputTokens: 99, outputTokens: 99)
        )

        #expect(app.selectedProviderUsage?.requests == 2)
        #expect(app.selectedProviderUsage?.inputTokens == 10)
        #expect(app.selectedProviderUsage?.outputTokens == 5)
    }

    @Test(arguments: ["account", "provider", "both"], [false, true])
    @MainActor func lateTurnUsageKeepsTheRequestAccountAndProvider(change: String, fails: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-usage-attribution-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(fileURL: root.appending(path: "settings.json"))
        try await store.save(FiliconSettings(accountScope: "original"))
        let conversation = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000000071")!,
            providerID: "fake", modelID: "fixture", updatedAt: Date(timeIntervalSince1970: 1_000))
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([conversation])
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await app.bootstrap()
        app.settings = try await store.update { $0.accountScope = "original" }
        app.conversations = [conversation]
        app.selection = conversation.id
        let gate = UsageAttributionGate()
        await app.registry.register(UsageAttributionProvider(gate: gate, fails: fails))
        let id = try #require(app.selection)
        let index = try #require(app.conversations.firstIndex(where: { $0.id == id }))
        app.conversations[index].providerID = "fake"
        app.conversations[index].modelID = "fixture"
        await app.refreshModels()
        app.draft = "Isolated usage fixture"
        app.send()
        let received = await waitUntil {
            app.conversations.first(where: { $0.id == id })?.messages.contains(where: {
                $0.role == .assistant && $0.text == "USAGE_RECEIVED"
            }) == true
        }
        guard received else {
            await gate.release()
            Issue.record("The fixture never delivered usage: \(app.errorMessage ?? "no error")")
            return
        }

        // The request has already incurred usage. A later UI/settings change
        // cannot change which account and provider owned that request.
        if change != "provider" {
            app.settings = try await store.update { $0.accountScope = "other" }
        }
        if change != "account" { app.conversations[index].providerID = "other-provider" }
        // This pending UI preference is independent of the usage writer.
        app.settings.theme = .dark
        await gate.release()
        #expect(await waitUntil { !app.running.contains(id) })
        #expect(await waitUntil { !app.settings.usageByAccount.isEmpty })
        let saved = try await store.load()
        let expected: [String: AccountUsageCounters] = ["original": .init(providers: ["fake": .init(
            requests: 1, inputTokens: 11, outputTokens: 4,
            cacheReadTokens: 3, cacheWriteTokens: 2, costMicros: 250)])]
        expectNoDifference(saved.usageByAccount, expected)
        expectNoDifference(app.settings.usageByAccount, expected)
        #expect(saved.accountScope == (change == "provider" ? "original" : "other"))
        #expect(app.settings.accountScope == saved.accountScope)
        #expect(app.settings.theme == .dark)
        #expect(saved.theme == .system)
        if change != "provider" { #expect(app.selectedProviderUsage == nil) }
    }

    @Test @MainActor func refreshUsesRegistrySnapshotForceRefreshAndNeverReplacesRemovedModel() async throws {
        let root = TestScratch.directory.appending(path: "filicon-provider-refresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let provider = AppCatalogProvider(
            id: "catalog-test",
            snapshot: .init(
                models: [.init(id: "available", displayName: "Available")],
                source: .builtInFallback,
                isStale: true,
                errorDescription: "offline"
            )
        )
        await app.registry.register(provider)
        let conversation = Conversation(providerID: "catalog-test", modelID: "removed", reasoningEffort: .disabled)
        app.conversations = [conversation]
        app.selection = conversation.id

        await app.refreshModels(forceRefresh: true)

        #expect(app.availableModels.map(\.id) == ["available"])
        #expect(app.selectedConversation?.modelID == "removed")
        #expect(app.modelCatalogSource == .builtInFallback)
        #expect(app.isModelCatalogStale)
        #expect(app.modelCatalogError == "offline")
        #expect(app.modelCatalogLastUpdated != nil)
        #expect(app.modelCatalogProviderID == "catalog-test")
        #expect(app.modelCatalogConversationID == conversation.id)
        #expect(await provider.forceRefreshCount() == 1)
        #expect(app.selectedConversationConfigurationError?.contains("not available") == true)
    }

    @Test @MainActor func unsupportedEffortResetsDisabledAndPersistsAcrossRestart() async throws {
        let root = TestScratch.directory.appending(path: "filicon-provider-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let provider = AppCatalogProvider(
            id: "catalog-test",
            snapshot: .init(models: [.init(id: "plain")], source: .dynamic)
        )
        await app.registry.register(provider)
        let conversation = Conversation(providerID: "catalog-test", modelID: "plain", reasoningEffort: .high)
        app.conversations = [conversation]
        app.selection = conversation.id

        await app.refreshModels()
        #expect(app.selectedConversation?.reasoningEffort == .disabled)

        let stored = try await ConversationStore(fileURL: root.appending(path: "conversations.json")).load()
        #expect(stored.first(where: { $0.id == conversation.id })?.reasoningEffort == .disabled)
    }

    @Test(arguments: [ReasoningEffort.high, .max])
    @MainActor func sendAndResendPropagateEffortAndUnsupportedConfigurationCannotSend(effort: ReasoningEffort) async throws {
        let root = TestScratch.directory.appending(path: "filicon-provider-send-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)

        await app.bootstrap()
        let unsupportedID = try #require(app.selection)
        let unsupportedIndex = try #require(app.conversations.firstIndex(where: { $0.id == unsupportedID }))
        app.conversations[unsupportedIndex].providerID = "missing"
        app.conversations[unsupportedIndex].modelID = "removed"
        app.conversations[unsupportedIndex].reasoningEffort = .high
        await app.refreshModels()
        app.draft = "must stay"
        app.send()
        #expect(app.draft == "must stay")
        #expect(app.conversations[unsupportedIndex].messages.isEmpty)
        #expect(app.errorMessage?.contains("not available") == true || app.errorMessage?.contains("unavailable") == true)

        let probe = ProviderRequestProbe()
        let provider = AppCatalogProvider(
            id: "fake",
            snapshot: .init(models: [
                .init(id: "reasoner", capabilities: .init(reasoningEfforts: [.disabled, .high, .max]))
            ], source: .dynamic),
            requestProbe: probe
        )
        await app.registry.register(provider)
        let conversationID = try #require(app.selection)
        let index = try #require(app.conversations.firstIndex(where: { $0.id == conversationID }))
        app.conversations[index].providerID = "fake"
        app.conversations[index].modelID = "reasoner"
        await app.refreshModels()
        app.setReasoningEffort(effort)
        #expect(app.selectedConversation?.reasoningEffort == effort)
        app.draft = "send"
        app.send()
        #expect(await waitUntil { await probe.values().count == 1 },
            "Send did not start: \(app.errorMessage ?? "no error"), draft=\(app.draft), running=\(app.running.contains(conversationID))")
        #expect(await probe.values().first?.reasoningEffort == effort)

        #expect(await waitUntil { !app.running.contains(conversationID) })
        let failed = try #require(app.conversations[index].messages.last(where: {
            $0.role == .assistant && $0.deliveryStatus == .failed
        }))
        app.resend(messageID: failed.id)
        #expect(await waitUntil { await probe.values().count == 2 })
        #expect(await probe.values().last?.reasoningEffort == effort)
    }
}
