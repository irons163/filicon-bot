import Foundation
import AppKit
import SwiftUI
import Testing
import Vision
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconVoice
@testable import Filicon

private struct WorkflowDraftNoPrompt: AgentWorkflowPromptExecuting {
    func executePrompt(_ request: AgentWorkflowPromptRequest) async throws -> String { throw CancellationError() }
}
private struct WorkflowDraftAgentEnvelope: Encodable {
    let schemaVersion = 2
    let agents: [AgentProfile]
}

@Suite("Workflow draft action in App", .timeLimit(.minutes(1)))
@MainActor struct WorkflowDraftActionAppTests {
    @Test(arguments: ["approve", "deny", "cancel", "rebind", "account", "definition"])
    func appReviewsExactDraftBeforeWriting(scenario: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-draft-app-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = AgentProfile(name: "Draft owner")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(WorkflowDraftAgentEnvelope(agents: [profile])).write(to: root.appending(path: "agents.json"), options: .atomic)
        var chat = Conversation(title: "Target")
        chat.agentBinding = .init(accountID: "local", agentID: profile.id)
        let db = root.appending(path: "conversations.sqlite3")
        let repository = try ConversationRepository(databaseURL: db)
        try await repository.save([chat])
        let json = "{\"conversation_id\":\"\(chat.id.uuidString)\",\"text\":\"Only this reviewed text\"}"
        let workflow = try AgentWorkflow(id: "draft-action", agentID: profile.id, name: "Draft workflow",
            steps: [.action(name: "create_draft", payload: json)]).validated()
        let workflows = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: workflows, options: .atomic)
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await drafts.save(ComposerDraft(text: "Existing user draft"), for: chat.id, accountID: "local")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let dispatcher = try #require(model.workflowActionDispatcher)
        let executor = AuthorizedAgentWorkflowExecutor(promptExecutor: WorkflowDraftNoPrompt(),
                                                        actionAuthorizer: dispatcher, actionHandler: dispatcher)
        model.workflowService = WorkflowService(store: try AgentWorkflowStore(persistenceURL: workflows),
            runtime: AgentWorkflowRuntime(executor: executor), executionScope: model.workflowExecutionScope)
        await model.bootstrap()
        model.setWorkflowRuntimeActive(false)
        await model.setAutomationRuntimeActive(false)
        let run = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { run.cancel() }
        let deadline = ContinuousClock.now + .seconds(8)
        while model.workflowActionReviews.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let review = try #require(model.workflowActionReviews.first)
        #expect(review.plan.accountID == "local" && review.plan.request.agentID == profile.id)
        #expect(review.plan.payload == .draft(conversationID: chat.id, text: "Only this reviewed text"))
        if scenario == "approve" { try await checkReviewPresentation(review) }
        switch scenario {
        case "approve": await model.resolveWorkflowActionReview(review, approve: true)
        case "deny": await model.resolveWorkflowActionReview(review, approve: false)
        case "cancel": await model.cancelWorkflowRun(id: review.plan.request.runID)
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        case "definition":
            var changed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: workflows)) as? [String: Any])
            changed["storeRevision"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: changed).write(to: workflows, options: .atomic)
            await model.resolveWorkflowActionReview(review, approve: true)
        default:
            var changed = chat; changed.agentBinding = .init(accountID: "other", agentID: UUID())
            try await repository.save([changed]); try await repository.save([chat])
            await model.resolveWorkflowActionReview(review, approve: true)
        }
        await run.value
        #expect(try await drafts.snapshot(for: chat.id, accountID: "local").text == "Existing user draft")
        let staged = try await drafts.preservedDrafts(for: chat.id, accountID: "local")
        #expect(staged.map(\.draft.text) == (scenario == "approve" ? ["Only this reviewed text"] : []))
        let runs = await model.workflowService?.runs(workflowID: workflow.id)
        #expect(runs?.first?.status == (scenario == "approve" ? .succeeded : ["cancel", "account"].contains(scenario) ? .cancelled : .failed))
    }

    private func checkReviewPresentation(_ review: WorkflowActionPendingReview) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: WorkflowActionReviewCard(review: review, isResolving: false, resolve: { _ in })
                        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(dark ? Color.black : Color.white)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 640, height: 700)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.contentView = host
                    defer { window.contentView = nil }
                    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    #expect(!png.isEmpty)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try png.write(to: output.appending(path: "workflow-draft-review-\(language)-\(dark ? "dark" : "light").png"))
                    }
                    if language == "en" {
                        let recognition = VNRecognizeTextRequest()
                        recognition.recognitionLevel = .accurate; recognition.recognitionLanguages = ["en-US"]
                        try VNImageRequestHandler(cgImage: #require(bitmap.cgImage)).perform([recognition])
                        let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                        #expect(text.contains("Only this reviewed text"))
                        #expect(text.contains("Conversation ID") && text.contains("Agent ID"))
                        #expect(text.contains("Approve draft") && text.contains("Deny"))
                    }
                }
            }
        }
    }
}

private final class AppWorkflowNotificationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AgentWorkflowActionPayload] = []
    let reject: Bool
    init(reject: Bool = false) { self.reject = reject }
    var values: [AgentWorkflowActionPayload] { lock.withLock { stored } }
    func submit(_ plan: AgentWorkflowActionReviewPlan) throws {
        try plan.commitFenced {
            if reject { throw WorkflowNotificationError.permissionDenied }
            lock.withLock { stored.append(plan.payload) }
        }
    }
}

@Suite("Workflow local notification in App", .timeLimit(.minutes(1)))
@MainActor struct WorkflowNotificationActionAppTests {
    @Test(arguments: ["approve", "deny", "cancel", "account", "definition", "system-error"])
    func appReviewsExactLocalNotificationBeforeSubmission(scenario: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-notification-app-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = AgentProfile(name: "Notification owner")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(WorkflowDraftAgentEnvelope(agents: [profile])).write(to: root.appending(path: "agents.json"), options: .atomic)
        let json = #"{"title":"Reviewed title","body":"Reviewed local notification"}"#
        let workflow = try AgentWorkflow(id: "notification-action", agentID: profile.id, name: "Notification workflow",
            steps: [.action(name: "notify", payload: json)]).validated()
        let workflows = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: workflows, options: .atomic)
        let probe = AppWorkflowNotificationProbe(reject: scenario == "system-error")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             workflowNotificationOverride: { try probe.submit($0) })
        let dispatcher = try #require(model.workflowActionDispatcher)
        let executor = AuthorizedAgentWorkflowExecutor(promptExecutor: WorkflowDraftNoPrompt(),
                                                        actionAuthorizer: dispatcher, actionHandler: dispatcher)
        model.workflowService = WorkflowService(store: try AgentWorkflowStore(persistenceURL: workflows),
            runtime: AgentWorkflowRuntime(executor: executor), executionScope: model.workflowExecutionScope)
        await model.bootstrap()
        model.setWorkflowRuntimeActive(false); await model.setAutomationRuntimeActive(false)
        let run = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { run.cancel() }
        let deadline = ContinuousClock.now + .seconds(8)
        while model.workflowActionReviews.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let review = try #require(model.workflowActionReviews.first)
        #expect(review.plan.payload == .notification(title: "Reviewed title", body: "Reviewed local notification"))
        #expect(review.destination == nil)
        if scenario == "approve" { try await checkNotificationPresentation(review) }
        switch scenario {
        case "approve", "system-error": await model.resolveWorkflowActionReview(review, approve: true)
        case "deny": await model.resolveWorkflowActionReview(review, approve: false)
        case "cancel": await model.cancelWorkflowRun(id: review.plan.request.runID)
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        default:
            var changed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: workflows)) as? [String: Any])
            changed["storeRevision"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: changed).write(to: workflows, options: .atomic)
            await model.resolveWorkflowActionReview(review, approve: true)
        }
        await run.value
        #expect(probe.values == (scenario == "approve" ? [.notification(title: "Reviewed title", body: "Reviewed local notification")] : []))
        let runs = await model.workflowService?.runs(workflowID: workflow.id)
        #expect(runs?.first?.status == (scenario == "approve" ? .succeeded : ["cancel", "account"].contains(scenario) ? .cancelled : .failed))
    }

    private func checkNotificationPresentation(_ review: WorkflowActionPendingReview) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: WorkflowActionReviewCard(review: review, isResolving: false, resolve: { _ in })
                        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(dark ? Color.black : Color.white)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 640, height: 700)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.contentView = host
                    defer { window.contentView = nil }
                    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    #expect(!png.isEmpty)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try png.write(to: output.appending(path: "workflow-notification-review-\(language)-\(dark ? "dark" : "light").png"))
                    }
                    if language == "en" {
                        let recognition = VNRecognizeTextRequest()
                        recognition.recognitionLevel = .accurate; recognition.recognitionLanguages = ["en-US"]
                        try VNImageRequestHandler(cgImage: #require(bitmap.cgImage)).perform([recognition])
                        let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                        #expect(text.contains("Reviewed title") && text.contains("Reviewed local notification"))
                        #expect(text.contains("Approve notification") && text.contains("Deny"))
                    }
                }
            }
        }
    }
}

@Suite("Workflow transcript note in App", .timeLimit(.minutes(1)))
@MainActor struct WorkflowTranscriptNoteAppTests {
    @Test(arguments: ["approve", "deny", "cancel", "rebind", "account", "definition"])
    func appReviewsExactNoteBeforeCanonicalAppend(scenario: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-note-app-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = AgentProfile(name: "Note owner")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(WorkflowDraftAgentEnvelope(agents: [profile])).write(to: root.appending(path: "agents.json"), options: .atomic)
        var chat = Conversation(title: "Target", messages: [.init(role: .user, text: "Existing message")])
        chat.agentBinding = .init(accountID: "local", agentID: profile.id)
        let db = root.appending(path: "conversations.sqlite3"), repository = try ConversationRepository(databaseURL: db)
        try await repository.save([chat])
        let json = "{\"conversation_id\":\"\(chat.id.uuidString)\",\"text\":\"Only this reviewed note\"}"
        let workflow = try AgentWorkflow(id: "note-action", agentID: profile.id, name: "Note workflow",
            steps: [.action(name: "append_transcript_note", payload: json)]).validated()
        let workflows = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: workflows, options: .atomic)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let dispatcher = try #require(model.workflowActionDispatcher)
        let executor = AuthorizedAgentWorkflowExecutor(promptExecutor: WorkflowDraftNoPrompt(),
                                                        actionAuthorizer: dispatcher, actionHandler: dispatcher)
        model.workflowService = WorkflowService(store: try AgentWorkflowStore(persistenceURL: workflows),
            runtime: AgentWorkflowRuntime(executor: executor), executionScope: model.workflowExecutionScope)
        await model.bootstrap()
        model.setWorkflowRuntimeActive(false); await model.setAutomationRuntimeActive(false)
        model.selectRoute(.conversation(chat.id)); try await model.loadAllMessages(for: chat.id)
        let run = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { run.cancel() }
        let deadline = ContinuousClock.now + .seconds(8)
        while model.workflowActionReviews.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let review = try #require(model.workflowActionReviews.first)
        #expect(review.plan.payload == .transcriptNote(conversationID: chat.id, text: "Only this reviewed note"))
        if scenario == "approve" { try await checkNotePresentation(review) }
        switch scenario {
        case "approve": await model.resolveWorkflowActionReview(review, approve: true)
        case "deny": await model.resolveWorkflowActionReview(review, approve: false)
        case "cancel": await model.cancelWorkflowRun(id: review.plan.request.runID)
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        case "definition":
            var changed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: workflows)) as? [String: Any])
            changed["storeRevision"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: changed).write(to: workflows, options: .atomic)
            await model.resolveWorkflowActionReview(review, approve: true)
        default:
            var changed = chat; changed.agentBinding = .init(accountID: "other", agentID: UUID())
            try await repository.save([changed]); try await repository.save([chat])
            await model.resolveWorkflowActionReview(review, approve: true)
        }
        await run.value
        let saved = try #require(try await repository.conversation(id: chat.id))
        let notes = saved.messages.filter { $0.transcriptCards.contains { $0.payload == .notice(.init(title: "Workflow note", message: "Only this reviewed note")) } }
        #expect(notes.count == (scenario == "approve" ? 1 : 0))
        if let note = notes.first {
            #expect(note.role == .system && note.text.isEmpty)
            #expect(model.conversations.first(where: { $0.id == chat.id })?.messages.contains(where: { $0.id == note.id }) == true)
            let presentation = TranscriptCardPresenter.presentation(for: try #require(note.transcriptCards.first))
            #expect(presentation.detail == "Only this reviewed note")
        }
        #expect(saved.messages.contains { $0.text == "Existing message" })
        let runs = await model.workflowService?.runs(workflowID: workflow.id)
        #expect(runs?.first?.status == (scenario == "approve" ? .succeeded : ["cancel", "account"].contains(scenario) ? .cancelled : .failed))
    }

    private func checkNotePresentation(_ review: WorkflowActionPendingReview) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: WorkflowActionReviewCard(review: review, isResolving: false, resolve: { _ in })
                        .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(dark ? Color.black : Color.white)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 640, height: 700)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.contentView = host; defer { window.contentView = nil }
                    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    #expect(!png.isEmpty)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try png.write(to: output.appending(path: "workflow-note-review-\(language)-\(dark ? "dark" : "light").png"))
                    }
                    if language == "en" {
                        let recognition = VNRecognizeTextRequest()
                        recognition.recognitionLevel = .accurate; recognition.recognitionLanguages = ["en-US"]
                        try VNImageRequestHandler(cgImage: #require(bitmap.cgImage)).perform([recognition])
                        let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                        #expect(text.contains("Only this reviewed note") && text.contains("Conversation ID"))
                        #expect(text.contains("Approve note") && text.contains("Deny"))
                    }
                }
            }
        }
    }
}
