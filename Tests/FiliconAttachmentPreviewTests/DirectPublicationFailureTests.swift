import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
import FiliconAgents
import FiliconPersistence
@testable import Filicon

private final class InitialInputProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [String] = []
    func record(_ text: String) { lock.withLock { requests.append(text) } }
    var count: Int { lock.withLock { requests.count } }
    var inputs: [String] { lock.withLock { requests } }
}

private struct InitialInputProvider: AIProvider {
    let probe: InitialInputProbe
    let descriptor = ProviderDescriptor(id: "initial-input", displayName: "Initial input", requiresAPIKey: false,
        supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .document]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        probe.record(request.messages.last(where: { $0.role == .user })?.text ?? "")
        return AsyncThrowingStream { continuation in
            continuation.yield(.textDelta("Saved answer"))
            continuation.yield(.completed(.stop))
            continuation.finish()
        }
    }
}

private final class InitialInputLateCommitHold: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var armed = false
    private var entered = false
    private var released = false
    private let fails: Bool
    private let point: StorageQuotaFaultPoint
    init(fails: Bool = true, point: StorageQuotaFaultPoint = .afterCommitPersist) { self.fails = fails; self.point = point }
    func arm() { lock.withLock { armed = true } }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() {
        lock.withLock { if !released { released = true; signal.signal() } }
    }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        lock.lock()
        guard armed, point == self.point else { lock.unlock(); return }
        armed = false; entered = true; lock.unlock()
        #expect(signal.wait(timeout: .now() + 10) == .success)
        if fails { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class PublicationSaveFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private let point: StorageQuotaFaultPoint
    init(_ point: StorageQuotaFaultPoint) { self.point = point }
    func arm() { lock.lock(); defer { lock.unlock() }; armed = true }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        lock.lock(); defer { lock.unlock() }
        if armed && self.point == point {
            armed = false
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private struct RetryingPublicationProvider: AIProvider {
    let fault: PublicationSaveFault
    let failSecond: Bool
    var cloud = false
    let descriptor = ProviderDescriptor(id: "publication-failure", displayName: "Publication failure", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            do {
                let count = request.toolExchanges.count
                let failureIndex = failSecond ? 1 : 0
                if count == failureIndex { fault.arm() }
                if count == failureIndex + 1 {
                    let result = try #require(request.toolExchanges.last?.results.first)
                    #expect(result.isError)
                    #expect(!result.wireText.contains("Saved message receipt:"))
                }
                if count < failureIndex + 2 {
                    let isCloud = cloud && !(failSecond && count == 0)
                    let call = try NormalizedToolCall(id: .init(rawValue: "attempt-\(count)"), name: "SendMessage",
                        argumentsJSON: JSONEncoder().encode(isCloud ? ["type": "cursor-agent", "bcId": "retry-cloud"] :
                            ["text": failSecond && count == 0 ? "Progress" : "Retry-safe answer"]))
                    continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                    continuation.yield(.toolCallCompleted(call))
                    continuation.yield(.completed(.toolUse))
                } else {
                    let result = try #require(request.toolExchanges.last?.results.first)
                    #expect(!result.isError)
                    #expect(result.wireText.contains("Saved message receipt:"))
                    continuation.yield(.completed(.stop))
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
}

// These fault fixtures intentionally block a storage callback until their own
// main-actor task releases it. Running dozens at once can starve those tasks.
@Suite("Direct publication save failures", .serialized)
struct DirectPublicationFailureTests {
    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReservationPersist], [false, true])
    @MainActor func failedInitialInputCannotBeSavedByALaterCard(point: StorageQuotaFaultPoint, attachment: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-initial-input-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = PublicationSaveFault(point), probe = InitialInputProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        let store = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        await model.registry.register(InitialInputProvider(probe: probe))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "initial-input"
        model.conversations[ci].modelID = "test"
        let cardID = UUID()
        var prior = ChatMessage(role: .assistant, text: "Existing notice")
        prior.transcriptCards = [.init(id: cardID, lifecycle: .waiting,
            payload: .notice(.init(title: "Notice", message: "Dismiss after failed input")),
            actions: [.init(id: "dismiss", label: "Dismiss", intent: .dismiss(cardID: cardID))])]
        model.conversations[ci].messages = [prior]
        await model.refreshModels()
        let originalTitle = model.conversations[ci].title
        if attachment {
            let url = root.appending(path: "input.txt")
            try Data("Original input bytes".utf8).write(to: url)
            model.importAttachments([url])
            let importDeadline = ContinuousClock.now + .seconds(10)
            while model.isImportingAttachments, ContinuousClock.now < importDeadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!model.isImportingAttachments)
            #expect(model.pendingAttachments.count == 1)
        }
        let pendingAttachments = model.pendingAttachments
        model.replyingToMessageID = prior.id
        model.draft = "Input whose save must fail"
        fault.arm()
        model.send()
        let deadline = ContinuousClock.now + .seconds(10)
        while model.running.contains(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.running.contains(id))
        expectNoDifference(probe.count, 0)
        expectNoDifference(model.draft, "Input whose save must fail")
        expectNoDifference(model.conversations[ci].messages.map(\.id), [prior.id])
        expectNoDifference(model.conversations[ci].title, originalTitle)
        expectNoDifference(model.pendingAttachments, pendingAttachments)
        expectNoDifference(model.replyingToMessageID, prior.id)
        model.handleTranscriptCardIntent(.dismiss(cardID: cardID))
        var saved = try await store.conversation(id: id)
        while saved?.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle != .retired,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            saved = try await store.conversation(id: id)
        }
        let durable = try #require(saved)
        #expect(durable.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle == .retired)
        expectNoDifference(durable.messages.map(\.id), [prior.id])
        model.send()
        let retryDeadline = ContinuousClock.now + .seconds(10)
        while model.running.contains(id), ContinuousClock.now < retryDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.running.contains(id))
        expectNoDifference(probe.inputs, ["Input whose save must fail"])
        let retried = try #require(try await store.conversation(id: id))
        expectNoDifference(retried.messages.filter { $0.role == .user }.map(\.text), ["Input whose save must fail"])
        expectNoDifference(retried.messages.filter { $0.role == .assistant }.map(\.text), ["Existing notice", "Saved answer"])
        let input = try #require(retried.messages.first { $0.role == .user })
        expectNoDifference(input.replyToMessageID, prior.id)
        expectNoDifference(input.attachments, pendingAttachments)
        if let metadata = input.attachments.first {
            let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
            let bytes = try await lifecycle.data(for: metadata, owner: .init(conversationID: id, messageID: input.id))
            expectNoDifference(bytes, Data("Original input bytes".utf8))
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
        expectNoDifference(usage.projectedBytes, usage.committedBytes)
    }

    @Test(arguments: ["failure", "cancel", "supersede", "success"])
    @MainActor func queuedInitialInputWaitsForNativeCardSaves(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-queued-input-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = PublicationSaveFault(.afterReservationPersist), probe = InitialInputProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        let store = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        await model.registry.register(InitialInputProvider(probe: probe))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "initial-input"
        model.conversations[ci].modelID = "test"
        let cardIDs = [UUID(), UUID()]
        var prior = ChatMessage(role: .assistant, text: "Existing notices")
        prior.transcriptCards = cardIDs.map { cardID in
            .init(id: cardID, lifecycle: .waiting, payload: .notice(.init(title: "Notice", message: "Native save first")),
                actions: [.init(id: "dismiss", label: "Dismiss", intent: .dismiss(cardID: cardID))])
        }
        model.conversations[ci].messages = [prior]
        await model.refreshModels()
        try await model.loadAllMessages(for: id)
        let hold = try SidebarApprovalWriteHold(databaseURL: root.appending(path: "conversations.sqlite3"))
        defer { hold.close() }
        try hold.hold()
        let deadline = ContinuousClock.now + .seconds(10)
        for cardID in cardIDs {
            model.handleTranscriptCardIntent(.dismiss(cardID: cardID))
            while model.conversations[ci].messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle != .retired,
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(model.conversations[ci].messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle == .retired)
        }
        if mode == "failure" { fault.arm() }
        model.draft = "Queued original input"
        model.send()
        try await Task.sleep(for: .milliseconds(20))
        expectNoDifference(model.conversations[ci].messages.map(\.id), [prior.id])
        expectNoDifference(probe.count, 0)
        if mode == "cancel" || mode == "supersede" { model.cancel() }
        if mode == "supersede" { model.draft = "Replacement input"; model.send() }
        hold.release()
        var saved = try await store.conversation(id: id)
        // Stop clears running before the queued input task restores its draft.
        while model.running.contains(id) || ((mode == "failure" || mode == "cancel") && model.draft != "Queued original input")
            || !cardIDs.allSatisfy({ cardID in saved?.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle == .retired }),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); saved = try await store.conversation(id: id)
        }
        #expect(!model.running.contains(id))
        let durable = try #require(saved)
        let inputs = mode == "success" ? ["Queued original input"] : mode == "supersede" ? ["Replacement input"] : []
        expectNoDifference(probe.inputs, inputs)
        expectNoDifference(durable.messages.filter { $0.role == .user }.map(\.text), inputs)
        for cardID in cardIDs { #expect(durable.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle == .retired) }
        if mode == "failure" || mode == "cancel" { expectNoDifference(model.draft, "Queued original input") }
    }

    @Test(arguments: [false, true])
    @MainActor func lateInitialSaveErrorFinishesCommittedTurn(attachment: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-late-input-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = PublicationSaveFault(.afterCommitPersist), probe = InitialInputProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        let store = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        await model.registry.register(InitialInputProvider(probe: probe))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "initial-input"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        if attachment {
            let url = root.appending(path: "late-input.txt")
            try Data("Late commit input bytes".utf8).write(to: url)
            model.importAttachments([url])
            let importDeadline = ContinuousClock.now + .seconds(10)
            while model.isImportingAttachments, ContinuousClock.now < importDeadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!model.isImportingAttachments)
            #expect(model.pendingAttachments.count == 1)
        }
        let capturedAttachments = model.pendingAttachments
        model.draft = "Already committed input"; fault.arm(); model.send()
        let deadline = ContinuousClock.now + .seconds(10)
        while model.running.contains(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.running.contains(id))
        expectNoDifference(probe.inputs, ["Already committed input"])
        expectNoDifference(model.draft, "")
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.map(\.id), model.conversations[ci].messages.map(\.id))
        expectNoDifference(saved.messages.filter { $0.role == .user }.map(\.text), ["Already committed input"])
        #expect(saved.messages.count == 2)
        let answer = try #require(saved.messages.first { $0.role == .assistant })
        expectNoDifference(answer.text, "Saved answer")
        expectNoDifference(answer.deliveryStatus, .succeeded)
        let input = try #require(saved.messages.first { $0.role == .user })
        expectNoDifference(input.attachments, capturedAttachments)
        #expect(model.pendingAttachments.isEmpty)
        if let metadata = input.attachments.first {
            let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
            let bytes = try await lifecycle.data(for: metadata, owner: .init(conversationID: id, messageID: input.id))
            expectNoDifference(bytes, Data("Late commit input bytes".utf8))
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
        expectNoDifference(usage.projectedBytes, usage.committedBytes)
        model.send()
        expectNoDifference(probe.count, 1)
    }

    @Test(arguments: ["cancel", "supersede", "account", "delete"],
        [false, true].flatMap { bound in [false, true].flatMap { attachment in [false, true].map { (bound, attachment, $0) } } })
    @MainActor func lateInitialSaveReceiptCannotReviveRevokedInput(mode: String, scenario: (Bool, Bool, Bool)) async throws {
        let (bound, attachment, lateError) = scenario
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-revoked-late-input-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hold = InitialInputLateCommitHold(fails: lateError), probe = InitialInputProbe()
        defer { hold.release() }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try hold.inject($0) })
        await model.bootstrap()
        let store = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        await model.registry.register(InitialInputProvider(probe: probe))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "initial-input"; model.conversations[ci].modelID = "test"
        if bound {
            let agent = try #require(await model.createAgent(name: "Input owner", summary: "", instructions: "Retain input owner",
                providerID: "initial-input", modelID: "test"))
            model.conversations[ci].agentBinding = .init(accountID: "local", agentID: agent.id)
        }
        let cardID = UUID()
        var prior = ChatMessage(role: .assistant, text: "Existing receipt notice")
        prior.transcriptCards = [.init(id: cardID, lifecycle: .waiting,
            payload: .notice(.init(title: "Notice", message: "Native completion barrier")),
            actions: [.init(id: "dismiss", label: "Dismiss", intent: .dismiss(cardID: cardID))])]
        model.conversations[ci].messages = [prior]
        await model.refreshModels()
        if attachment {
            let url = root.appending(path: "cancelled-input.txt")
            try Data("Keep cancelled input bytes".utf8).write(to: url)
            model.importAttachments([url])
            let importDeadline = ContinuousClock.now + .seconds(10)
            while model.isImportingAttachments, ContinuousClock.now < importDeadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!model.isImportingAttachments)
            #expect(model.pendingAttachments.count == 1)
        }
        let originalAttachments = model.pendingAttachments
        let generation = model.directReferenceGeneration
        model.draft = "Revoked committed input"; hold.arm(); model.send()
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        expectNoDifference(probe.count, 0)
        let committed = try #require(try await store.conversation(id: id))
        expectNoDifference(committed.messages.filter { $0.role == .user }.map(\.text), ["Revoked committed input"])
        var transition: Task<Void, Never>?
        if mode == "account" {
            transition = Task { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
            while model.directReferenceGeneration == generation, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(model.directReferenceGeneration != generation)
        } else if mode == "delete" {
            model.deleteMessage(id: try #require(committed.messages.first { $0.role == .user }?.id))
        } else { model.cancel() }
        if mode == "supersede" { model.draft = "Fresh replacement input"; model.send() }
        hold.release()
        await transition?.value
        model.handleTranscriptCardIntent(.dismiss(cardID: cardID))
        var saved = try await store.conversation(id: id)
        while model.running.contains(id) || saved?.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle != .retired,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); saved = try await store.conversation(id: id)
        }
        #expect(!model.running.contains(id))
        let durable = try #require(saved)
        #expect(durable.messages.flatMap(\.transcriptCards).first(where: { $0.id == cardID })?.lifecycle == .retired)
        expectNoDifference(probe.inputs, mode == "supersede" ? ["Fresh replacement input"] : [])
        let originalIDs = Set(committed.messages.map(\.id))
        if mode == "delete" {
            #expect(durable.messages.allSatisfy { $0.role != .user })
        } else { #expect(originalIDs.isSubset(of: Set(durable.messages.map(\.id)))) }
        expectNoDifference(durable.messages.filter { $0.role == .user }.map(\.text),
            mode == "delete" ? [] : mode == "supersede" ? ["Revoked committed input", "Fresh replacement input"] : ["Revoked committed input"])
        do {
            let originalAnswerID = try #require(committed.messages.last?.id)
            let originalAnswer = try #require(durable.messages.first { $0.id == originalAnswerID })
            expectNoDifference(originalAnswer.deliveryStatus, .cancelled)
            if mode == "cancel" { expectNoDifference(model.draft, "") }
        }
        if mode == "supersede" { expectNoDifference(model.draft, "") }
        if mode != "account" {
            #expect(model.pendingAttachments.isEmpty)
            if attachment, mode != "delete" {
                let user = try #require(durable.messages.first { $0.text == "Revoked committed input" })
                expectNoDifference(user.attachments, originalAttachments)
                let metadata = try #require(user.attachments.first)
                let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
                let bytes = try await lifecycle.data(for: metadata, owner: .init(conversationID: id, messageID: user.id))
                expectNoDifference(bytes, Data("Keep cancelled input bytes".utf8))
            }
            // A native card can be durable before the separate delete Task's
            // quota finalization finishes. Observe a fresh ledger each poll.
            var usage = await (try StorageQuotaLedger.live(dataRoot: root)).usage()
            while usage.reservationCount != 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
                usage = await (try StorageQuotaLedger.live(dataRoot: root)).usage()
            }
            expectNoDifference(usage.reservationCount, 0)
            expectNoDifference(usage.projectedBytes, usage.committedBytes)
            if mode == "cancel" {
                let answerID = try #require(committed.messages.last?.id)
                model.resend(messageID: answerID)
                while model.running.contains(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                #expect(!model.running.contains(id))
                expectNoDifference(probe.inputs, ["Revoked committed input"])
                let retried = try #require(try await store.conversation(id: id))
                expectNoDifference(retried.messages.map(\.id), durable.messages.map(\.id))
                expectNoDifference(retried.messages.first { $0.id == answerID }?.deliveryStatus, .succeeded)
            }
        }
    }

    @Test(arguments: ["same", "rebound", "recreated"],
        [false, true].flatMap { bound in [StorageQuotaFaultPoint.afterReservationPersist, .afterCommitPersist].map { (bound, $0) } })
    @MainActor func accountTransitionFencesInitialSaveAndPreservesNewWork(change: String, scenario: (Bool, StorageQuotaFaultPoint)) async throws {
        let (bound, point) = scenario
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-input-account-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hold = InitialInputLateCommitHold(fails: false, point: point), probe = InitialInputProbe()
        defer { hold.release() }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try hold.inject($0) })
        await model.bootstrap()
        let store = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        await model.registry.register(InitialInputProvider(probe: probe))
        let originalAgent = try #require(await model.createAgent(name: "Original input owner", summary: "", instructions: "Original owner",
            providerID: "initial-input", modelID: "test"))
        let newAgent = try #require(await model.createAgent(name: "New input owner", summary: "", instructions: "New owner",
            providerID: "initial-input", modelID: "test"))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "initial-input"; model.conversations[ci].modelID = "test"
        model.conversations[ci].title = "Original account boundary"
        model.conversations[ci].agentBinding = bound ? .init(accountID: "local", agentID: originalAgent.id) : nil
        let cardID = UUID()
        var prior = ChatMessage(role: .assistant, text: "Original canonical notice")
        prior.transcriptCards = [.init(id: cardID, lifecycle: .waiting, payload: .notice(.init(title: "Notice", message: "Initialize original owner")),
            actions: [.init(id: "dismiss", label: "Dismiss", intent: .dismiss(cardID: cardID))])]
        model.conversations[ci].messages = [prior]
        DirectMessageAddressing.assignMissing(in: &model.conversations[ci])
        model.handleTranscriptCardIntent(.dismiss(cardID: cardID))
        let deadline = ContinuousClock.now + .seconds(10)
        var before = try await store.conversation(id: id)
        while before?.messages.first?.transcriptCards.first?.lifecycle != .retired, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); before = try await store.conversation(id: id)
        }
        let initialized = try #require(before)
        #expect(initialized.messages.first?.transcriptCards.first?.lifecycle == .retired)
        await model.refreshModels()
        model.draft = "Old account pending input"; hold.arm(); model.send()
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        let oldIDs = Set(model.conversations[ci].messages.map(\.id)).subtracting(initialized.messages.map(\.id))
        #expect(oldIDs.count == 2)
        let oldAssistantID = try #require(model.conversations[ci].messages.last?.id)
        let savedWhileHeld = try #require(try await store.conversation(id: id))
        #expect(savedWhileHeld.messages.contains(where: { oldIDs.contains($0.id) }) == (point == .afterCommitPersist))
        await model.cancelAutoReviewApprovals(nextAccountID: "other")
        #expect(!model.isConversationWorking(id))
        var current = savedWhileHeld
        if change == "rebound" {
            current.agentBinding = .init(accountID: "local", agentID: newAgent.id)
            current.title = "New canonical owner title"
            try await store.upsert(current)
            current = try #require(try await store.conversation(id: id))
            model.conversations[ci] = current
        } else if change == "recreated" {
            try await store.delete(id: id)
            current = Conversation(id: id, title: "Recreated owner title", providerID: "initial-input", modelID: "test",
                messages: [.init(role: .assistant, text: "New owner canonical content")])
            current.agentBinding = .init(accountID: "local", agentID: newAgent.id)
            DirectMessageAddressing.assignMissing(in: &current)
            try await store.upsert(current)
            current = try #require(try await store.conversation(id: id))
            model.conversations[ci] = current
        }
        await model.refreshModels()
        model.draft = "New account input"; model.send()
        hold.release()
        while model.running.contains(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.running.contains(id))
        expectNoDifference(probe.inputs, ["New account input"])
        expectNoDifference(model.draft, "")
        let final = try #require(try await store.conversation(id: id))
        expectNoDifference(final.agentBinding, current.agentBinding)
        expectNoDifference(final.title, current.title)
        var prefix = current.messages
        if change == "same", point == .afterCommitPersist,
           let row = prefix.firstIndex(where: { $0.id == oldAssistantID }) { prefix[row].deliveryStatus = .cancelled }
        expectNoDifference(Array(final.messages.prefix(prefix.count)), prefix)
        expectNoDifference(final.messages.dropFirst(prefix.count).map(\.text), ["New account input", "Saved answer"])
        if change == "recreated" || point == .afterReservationPersist { #expect(oldIDs.isDisjoint(with: final.messages.map(\.id))) }
        if change == "rebound", point == .afterCommitPersist {
            expectNoDifference(final.messages.first { $0.id == oldAssistantID }?.deliveryStatus, .queued)
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReservationPersist, .afterCommitPersist], [true, false])
    @MainActor func failedSaveHasNoSuccessReceiptAndCanRetry(point: StorageQuotaFaultPoint, failSecond: Bool) async throws {
        try await checkRetry(point: point, failSecond: failSecond, cloud: false)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReservationPersist, .afterCommitPersist], [true, false])
    @MainActor func failedCloudSaveRollsBackCards(point: StorageQuotaFaultPoint, failSecond: Bool) async throws {
        try await checkRetry(point: point, failSecond: failSecond, cloud: true)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func failedThreadPublicationCanRetryAfterCommit(cloud: Bool, failSecond: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-publication-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ChatMessage(role: .user, text: "Thread root")
        let chat = Conversation(providerID: "publication-failure", modelID: "test", messages: [original])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([chat])
        let fault = PublicationSaveFault(.afterCommitPersist)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { try fault.inject($0) })
        await model.registry.register(RetryingPublicationProvider(fault: fault, failSecond: failSecond, cloud: cloud))
        await model.bootstrap(); await model.refreshModels()
        await model.loadDirectThreadDraft(conversationID: chat.id, rootID: original.id, generation: model.directReferenceGeneration)
        model.setDirectThreadDraft("Please answer", conversationID: chat.id, rootID: original.id)
        model.sendDirectThreadMessage(conversationID: chat.id, rootID: original.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while model.running.contains(chat.id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.running.contains(chat.id))
        let saved = try #require(try await store.conversation(id: chat.id))
        let answer = cloud ? try CursorAgentReference(bcID: "retry-cloud").summary : "Retry-safe answer"
        expectNoDifference(saved.messages.filter { $0.role == .assistant }.map(\.text), failSecond ? ["Progress", answer] : [answer])
        #expect(saved.messages.filter { $0.role == .assistant }.allSatisfy { $0.branched })
        let answerID = try #require(saved.messages.first { $0.text == answer }?.id)
        #expect(model.selectedConversation?.messages.contains { $0.id == answerID } == true)
        let beforeDeleteError = model.errorMessage
        model.deleteMessage(id: answerID)
        while ContinuousClock.now < deadline {
            if try await store.conversation(id: chat.id)?.messages.contains(where: { $0.id == answerID }) == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.conversation(id: chat.id)?.messages.contains(where: { $0.id == answerID }) == false,
            "Before delete: \(beforeDeleteError ?? "none"); delete error: \(model.errorMessage ?? "none")")
    }

    @MainActor private func checkRetry(point: StorageQuotaFaultPoint, failSecond: Bool, cloud: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-direct-save-failure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = PublicationSaveFault(point)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        await model.registry.register(RetryingPublicationProvider(fault: fault, failSecond: failSecond, cloud: cloud))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "publication-failure"
        model.conversations[ci].modelID = "test"
        await model.refreshModels()
        model.draft = "Please answer"
        model.send()
        for _ in 0..<600 {
            if !model.running.contains(id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.running.contains(id))
        let answer = cloud ? try CursorAgentReference(bcID: "retry-cloud").summary : "Retry-safe answer"
        let expected = failSecond ? ["Progress", answer] : [answer]
        expectNoDifference(model.conversations[ci].messages.filter { $0.role == .assistant }.map(\.text), expected)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.filter { $0.role == .assistant }.map(\.text), expected)
        let references = saved.messages.flatMap(\.transcriptCards).compactMap(\.externalCursorReference)
        expectNoDifference(references.map(\.bcID), cloud ? ["retry-cloud"] : [])
        let memory = try await store.recentTurnMemory(conversationID: id)
        expectNoDifference(memory.count, expected.count)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
        expectNoDifference(usage.projectedBytes, usage.committedBytes)
    }
}
