import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
import FiliconAgents
@testable import Filicon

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

private struct SilentPublicationProvider: AIProvider {
    let privateText: Bool
    let descriptor = ProviderDescriptor(id: "silent-publication", displayName: "Silent fixture", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            if privateText { continuation.yield(.textDelta("PRIVATE_MODEL_DRAFT")) }
            continuation.yield(.completed(.stop))
            continuation.finish()
        }
    }
}

@Suite("Direct publication save failures")
struct DirectPublicationFailureTests {
    @Test(arguments: [false, true])
    @MainActor func silentHumanTurnIsVisibleAndRetryable(privateText: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-direct-silent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(SilentPublicationProvider(privateText: privateText))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "silent-publication"
        model.conversations[ci].modelID = "test"
        await model.refreshModels()
        model.draft = "Please answer"
        model.send()
        for _ in 0..<600 {
            if !model.running.contains(id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let failed = try #require(model.conversations[ci].messages.last(where: { $0.role == .assistant }))
        #expect(failed.deliveryStatus == .failed)
        #expect(failed.text.isEmpty)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: id))
        #expect(saved.messages.last(where: { $0.id == failed.id })?.deliveryStatus == .failed)
        #expect(!saved.messages.contains(where: { $0.text.contains("PRIVATE_MODEL_DRAFT") }))
        model.resend(messageID: failed.id)
        for _ in 0..<600 {
            if !model.running.contains(id), model.conversations[ci].messages.first(where: { $0.id == failed.id })?.deliveryStatus == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.conversations[ci].messages.first(where: { $0.id == failed.id })?.deliveryStatus == .failed)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReservationPersist, .afterCommitPersist], [true, false])
    @MainActor func failedSaveHasNoSuccessReceiptAndCanRetry(point: StorageQuotaFaultPoint, failSecond: Bool) async throws {
        try await checkRetry(point: point, failSecond: failSecond, cloud: false)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReservationPersist, .afterCommitPersist], [true, false])
    @MainActor func failedCloudSaveRollsBackCards(point: StorageQuotaFaultPoint, failSecond: Bool) async throws {
        try await checkRetry(point: point, failSecond: failSecond, cloud: true)
    }

    @MainActor private func checkRetry(point: StorageQuotaFaultPoint, failSecond: Bool, cloud: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-direct-save-failure-\(UUID().uuidString)")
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
