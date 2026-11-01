import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private let appQuestionJSON = #"{"type":"widget","widget":{"prompt":"Which direction should we take?","helpText":"Choose a direction before implementation.","options":[{"label":"Review first","value":"@everyone review the design","description":"Check the layout and accessibility before writing files.","style":"primary"},{"label":"Start over","description":"Discuss a new approach.","style":"danger"}],"allowCustom":true}}"#

private actor AppQuestionProbe {
    var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private actor MailboxAnswerReminderGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async {
        guard !released else { return }
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private struct AppQuestionProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "question-fixture", displayName: "Questions", requiresAPIKey: false)
    let probe: AppQuestionProbe
    var swallowSuspension = false
    var publishMailboxReminder = false
    var publishQuestionResponse = false
    var mailboxAnswerMode = "draft"
    var reminderGate: MailboxAnswerReminderGate? = nil
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.textDelta(#"{"suggestions":[]}"#))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                do {
                    if request.messages.contains(where: { $0.role == .system && ($0.text.contains("answers or dismisses your saved question") || $0.text.contains("answers or dismisses your saved mailbox question")) }) {
                        let reminder = request.messages.contains { $0.text.contains("host-bound mailbox answer reminder") }
                        if publishMailboxReminder && reminder {
                            await reminderGate?.wait()
                            let result = try await executeTool(.init(id: "mailbox-answer-report", name: "SendMessage",
                                argumentsJSON: Data(#"{"text":"Decision after mailbox answer."}"#.utf8)))
                            #expect(!result.isError)
                        }
                        if publishQuestionResponse && !reminder {
                            let result = try await executeTool(.init(id: "question-response-report", name: "SendMessage",
                                argumentsJSON: Data(#"{"text":"Question handled."}"#.utf8)))
                            #expect(!result.isError)
                        }
                        if !reminder && mailboxAnswerMode == "invalid-publication" {
                            let result = try await executeTool(.init(id: "invalid-mailbox-answer", name: "SendMessage", argumentsJSON: Data(#"{"text":"  "}"#.utf8)))
                            #expect(result.isError)
                        }
                        if !reminder && mailboxAnswerMode == "invalid-delegation" {
                            let result = try await executeTool(.init(id: "invalid-mailbox-delegation", name: "SendToAgent",
                                argumentsJSON: Data(#"{"recipientID":"00000000-0000-0000-0000-000000000099","message":"Do not delegate"}"#.utf8)))
                            #expect(result.isError)
                        }
                        if !reminder && mailboxAnswerMode == "initial-publication" {
                            let result = try await executeTool(.init(id: "initial-mailbox-answer", name: "SendMessage", argumentsJSON: Data(#"{"text":"Already published."}"#.utf8)))
                            #expect(!result.isError)
                        }
                        let draft = mailboxAnswerMode == "pass" ? "PASS" :
                            mailboxAnswerMode == "oversized-draft" ? String(repeating: "x", count: 32_001) : "The answer was received."
                        continuation.yield(.textDelta(draft))
                        continuation.yield(.completed(.stop)); continuation.finish()
                        return
                    }
                    let call = try NormalizedToolCall(id: "question", name: "SendMessage", argumentsJSON: Data(appQuestionJSON.utf8))
                    do { _ = try await executeTool(call); Issue.record("Must not continue past a saved question") }
                    catch {
                        guard swallowSuspension else { throw error }
                        let late = try NormalizedToolCall(id: "late", name: "SendMessage", argumentsJSON: Data(#"{"text":"This must never publish"}"#.utf8))
                        do { _ = try await executeTool(late); Issue.record("Must reject late callbacks") }
                        catch {}
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Mailbox question app integration", .timeLimit(.minutes(1)))
@MainActor struct MailboxQuestionAppTests {
    @Test func stoppingMailboxAnswerReminderRejectsLatePublication() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-mailbox-answer-stop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sender = try #require(await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let asker = try #require(await model.createAgent(name: "Asker", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let probe = AppQuestionProbe(), gate = MailboxAnswerReminderGate()
        await model.registry.register(AppQuestionProvider(probe: probe, publishMailboxReminder: true, reminderGate: gate))
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: asker.id, text: "Discuss layout"))
        try await waitForMailbox(model)
        let original = try #require(model.agentMessages.first), question = try #require(original.delivery?.publications?.first)
        let scope = try #require(original.delivery?.originConversationID)
        await model.answerMailboxQuestion(incomingID: original.id, publicationID: question.id, answer: .option(0))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        await model.stopAgentMessages(scopeID: scope)
        await gate.release()
        try await waitForMailbox(model)
        #expect(entered)
        let response = try #require(model.agentMessages.last)
        #expect(response.delivery?.state == .cancelled)
        #expect((response.delivery?.publications ?? []).isEmpty)
        expectNoDifference(model.agentMessages.first?.delivery?.publications?.first?.question?.answer, .option(0))
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test(arguments: ["pass", "invalid-publication", "invalid-delegation", "initial-publication", "oversized-draft"])
    func mailboxAnswerDoesNotRepeatOtherActionsOrCompletedReports(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-mailbox-answer-boundary-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sender = try #require(await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let asker = try #require(await model.createAgent(name: "Asker", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let probe = AppQuestionProbe()
        await model.registry.register(AppQuestionProvider(probe: probe, mailboxAnswerMode: mode))
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: asker.id, text: "Discuss layout"))
        try await waitForMailbox(model)
        let original = try #require(model.agentMessages.first), question = try #require(original.delivery?.publications?.first)
        await model.answerMailboxQuestion(incomingID: original.id, publicationID: question.id, answer: .option(0))
        try await waitForMailbox(model)
        let requests = await probe.requests
        #expect(requests.count == 2)
        #expect(!requests.contains { $0.messages.contains { $0.text.contains("host-bound mailbox answer reminder") } })
        let publications = model.agentMessages.last?.delivery?.publications ?? []
        expectNoDifference(publications.map(\.text), mode == "initial-publication" ? ["Already published."] : [])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("@Stranger continue"), .dismissed])
    func answeredMailboxQuestionCanPublishItsPrivateDraft(answer: AgentQuestionAnswer) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-mailbox-answer-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sender = try #require(await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let asker = try #require(await model.createAgent(name: "Asker", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let probe = AppQuestionProbe()
        await model.registry.register(AppQuestionProvider(probe: probe, publishMailboxReminder: true))
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: asker.id, text: "Discuss layout"))
        try await waitForMailbox(model)
        let original = try #require(model.agentMessages.first)
        let question = try #require(original.delivery?.publications?.first)
        await model.answerMailboxQuestion(incomingID: original.id, publicationID: question.id, answer: answer)
        try await waitForMailbox(model)
        let reply = try #require(model.agentMessages.last)
        let requests = await probe.requests
        let reminders = requests.filter { $0.messages.contains { $0.text.contains("host-bound mailbox answer reminder") } }
        let publications = reply.delivery?.publications ?? []
        if answer == .dismissed {
            #expect(reminders.isEmpty && publications.isEmpty)
        } else {
            #expect(reminders.count == 1)
            if let request = reminders.first {
                #expect(request.messages.first?.text.contains(asker.id.uuidString) == true)
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.assistantText == "The answer was received." })
            }
            expectNoDifference(publications.map(\.text), ["Decision after mailbox answer."])
            expectNoDifference(publications.first?.senderID, asker.id)
        }
        expectNoDifference(reply.recipientID, asker.id)
        #expect(reply.delivery?.state == .completed)
        #expect(!publications.contains { $0.text.contains("The answer was received.") || $0.text.contains("host-bound mailbox answer reminder") })
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        expectNoDifference(reopened.agentMessages.last?.delivery?.publications?.map(\.text) ?? [], publications.map(\.text))
    }

    @Test(arguments: ["answer", "account", "archived"])
    func mailboxCardResumesOnlyItsAskerWithFreshApprovals(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-mailbox-question-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sender = try #require(await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let asker = try #require(await model.createAgent(name: "Asker", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let probe = AppQuestionProbe()
        await model.registry.register(AppQuestionProvider(probe: probe))
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: asker.id, text: "Discuss layout"))
        try await waitForMailbox(model)
        let incoming = try #require(model.agentMessages.first)
        let publication = try #require(incoming.delivery?.publications?.first)
        #expect(model.canAnswerMailboxQuestion(incoming, publication: publication))
        let permissions = await model.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        if mode == "account" { model.settings.accountScope = "other" }
        if mode == "archived" { await model.archiveAgent(id: asker.id) }
        await model.answerMailboxQuestion(incomingID: incoming.id, publicationID: publication.id, answer: .option(0))
        try await waitForMailbox(model)
        await model.answerMailboxQuestion(incomingID: incoming.id, publicationID: publication.id, answer: .option(0))
        try await waitForMailbox(model)
        let requests = await probe.requests
        expectNoDifference(requests.count, mode == "answer" ? 3 : 1)
        expectNoDifference(model.agentMessages.count, mode == "answer" ? 2 : 1)
        let afterPermissions = await model.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        expectNoDifference(afterPermissions, permissions)
        if mode == "answer" {
            if requests.count == 3 {
                #expect(requests[2].messages.contains { $0.text.contains("host-bound mailbox answer reminder") })
                expectNoDifference(requests[2].tools.map(\.name), ["SendMessage"])
            }
            expectNoDifference(model.agentMessages.last?.recipientID, asker.id)
            expectNoDifference(model.agentMessages.last?.delivery?.state, .completed)
            expectNoDifference(model.agentMessages.first?.delivery?.publications?.first?.question?.answer, .option(0))
            #expect(!model.canAnswerMailboxQuestion(incoming, publication: publication))
        }
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"], [false, true])
    func mailboxPublicationRendersQuestionInsteadOfDuplicatePrompt(language: String, dark: Bool) throws {
        try FiliconLocalization.$languageOverride.withValue(language) {
        let question = try AgentQuestion.parse(Data(#"{"prompt":"Which layout?","options":[{"label":"Compact"},{"label":"Spacious"}],"allowCustom":true}"#.utf8))
        var publication = RoomMessage(groupID: UUID(), senderID: UUID(), text: question.prompt)
        publication.question = GroupQuestion(question: question, accountID: "local", memberIDs: [])
        let original = RoomMessage(groupID: publication.groupID, senderID: publication.senderID,
            text: "Please review the layout. 請檢查版面配置。")
        publication.replyToMessageID = original.id
        let host = NSHostingView(rootView: AgentPublishedResponses(publications: [publication],
            replySource: { _ in original }, replyAuthor: { _ in "Designer / 設計師" }, canAnswer: { _ in true })
            .padding(16).frame(width: 420).background(FiliconTheme.canvas)
            .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        #expect(size.height > 100 && size.height < 800)
        expectNoDifference(size.width, 420)
        host.frame = .init(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
            let output = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "mailbox-question-\(language)-\(dark ? "dark" : "light").png"))
        }
        }
    }

    private func waitForMailbox(_ model: AppModel) async throws {
        for _ in 0..<600 where !model.runningAgentMessageScopes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.runningAgentMessageScopes.isEmpty)
    }
}

@Suite("Group question app integration", .timeLimit(.minutes(1)))
@MainActor struct GroupQuestionAppTests {
    private func fixture(swallow: Bool = false) async throws -> (URL, AppModel, AgentGroup, AppQuestionProbe, RoomMessage) {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-question-app-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "question-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Question team", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        let probe = AppQuestionProbe()
        await model.registry.register(AppQuestionProvider(probe: probe, swallowSuspension: swallow))
        await model.sendGroupMessage(groupID: group.id, text: "Discuss the design")
        #expect(model.errorMessage == nil)
        #expect(model.runningGroups.isEmpty && model.thinkingGroupMembers.isEmpty)
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        let question = try #require(model.groupMessages[group.id]?.first(where: { $0.question != nil }))
        expectNoDifference(question.senderID, engineer.id)
        #expect(model.canAnswerGroupQuestion(question))
        let tools = model.groupMessages[group.id, default: []].flatMap(\.toolActivities)
        expectNoDifference(tools.map(\.status), [.succeeded])
        return (root, model, group, probe, question)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("@Stranger explore another idea"), .dismissed])
    func answersResumeAskerWithoutBroadcastAndCannotBeRepeated(answer: AgentQuestionAnswer) async throws {
        let (root, model, group, probe, question) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let permissionBefore = await model.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        await model.groupQuestionAnswered(question, answer: answer)
        await model.groupQuestionAnswered(question, answer: answer)
        let requests = await probe.requests
        let expectedRequests = answer == .dismissed ? 2 : 3
        expectNoDifference(requests.count, expectedRequests)
        try #require(requests.count == expectedRequests)
        #expect(requests[1].messages.first?.text.contains(group.memberIDs[0].uuidString) == true)
        #expect(requests[1].messages.contains { $0.role == .system && $0.text.contains("not a tool approval") })
        expectNoDifference(requests[1].messages.last(where: { $0.role == .user })?.text, try question.question?.question.reply(for: answer))
        if answer != .dismissed {
            #expect(requests[2].messages.first?.text.contains(group.memberIDs[0].uuidString) == true)
            #expect(requests[2].messages.contains { $0.text.contains("host-bound reminder for the same group turn") })
            #expect(requests[2].toolExchanges.contains { $0.assistantText == "The answer was received." })
            expectNoDifference(requests[2].tools.map(\.name), ["SendMessage"])
        }
        let messages = model.groupMessages[group.id, default: []]
        expectNoDifference(messages.filter { $0.questionReplyTo == question.id }.count, 1)
        expectNoDifference(messages.first(where: { $0.id == question.id })?.question?.answer, answer)
        #expect(!model.canAnswerGroupQuestion(question))
        #expect(model.runningGroups.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        #expect(model.errorMessage == nil)
        let permissionAfter = await model.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        expectNoDifference(permissionAfter, permissionBefore)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("A custom answer"), .dismissed])
    func questionCardResponsesAreNotUsedAsHumanMemoryEvidence(answer: AgentQuestionAnswer) async throws {
        let (root, model, group, probe, question) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let askerID = try #require(question.senderID)
        let settings = try await model.memorySuggestionSnapshot(agentID: askerID).settings
        try await model.setMemorySuggestionsEnabled(true, expected: settings)
        let episodeSettings = try await model.memoryEpisodeSettings(agentID: askerID)
        try await model.setMemoryEpisodesEnabled(true, expected: episodeSettings)
        await model.registry.register(AppQuestionProvider(probe: probe, publishQuestionResponse: true))
        await model.groupQuestionAnswered(question, answer: answer)
        let messages = model.groupMessages[group.id, default: []]
        #expect(messages.contains { $0.senderID == askerID && $0.text == "Question handled." })
        let requests = await probe.requests
        #expect(!requests.contains { $0.messages.first?.text == AgentMemorySuggestionExtractor.instructions })
        let snapshot = try await model.memorySuggestionSnapshot(agentID: askerID)
        #expect(snapshot.suggestions.isEmpty)
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        let episode = try await reopened.memoryEpisodeSettings(accountID: "local", agentID: askerID)
        let progress = try await reopened.memoryEpisodeProgress(settings: episode, originID: group.id)
        #expect(progress?.turns.isEmpty != false)
    }

    @Test func providerSwallowingSuspensionCannotPublishLateOutput() async throws {
        let (root, model, group, _, _) = try await fixture(swallow: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.groupMessages[group.id, default: []].allSatisfy { !$0.text.contains("must never publish") })
    }

    @Test func restartKeepsQuestionActionableAndConcurrentAnswersPostOnce() async throws {
        let (root, _, group, probe, question) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        await restored.registry.register(AppQuestionProvider(probe: probe))
        let restoredQuestion = try #require(restored.groupMessages[group.id]?.first(where: { $0.id == question.id }))
        #expect(restored.canAnswerGroupQuestion(restoredQuestion))
        async let first: Void = restored.groupQuestionAnswered(restoredQuestion, answer: .option(0))
        async let second: Void = restored.groupQuestionAnswered(restoredQuestion, answer: .option(1))
        _ = await (first, second)
        expectNoDifference(restored.groupMessages[group.id, default: []].filter { $0.questionReplyTo == question.id }.count, 1)
        let requests = await probe.requests
        expectNoDifference(requests.count, 3)
        if requests.count == 3 {
            #expect(requests[2].messages.first?.text.contains(group.memberIDs[0].uuidString) == true)
            #expect(requests[2].messages.contains { $0.text.contains("host-bound reminder for the same group turn") })
            expectNoDifference(requests[2].tools.map(\.name), ["SendMessage"])
        }
    }

    @Test(arguments: ["account", "members", "archive"])
    func staleQuestionCannotResume(mode: String) async throws {
        let (root, model, group, probe, question) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        if mode == "account" { model.settings.accountScope = "other" }
        if mode == "members" {
            await model.updateGroupMembers(groupID: group.id, memberIDs: [group.memberIDs[1]])
            await model.updateGroupMembers(groupID: group.id, memberIDs: group.memberIDs)
        }
        if mode == "archive" { await model.archiveAgent(id: group.memberIDs[0]) }
        #expect(!model.canAnswerGroupQuestion(question))
        await model.groupQuestionAnswered(question, answer: .option(0))
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        #expect(model.groupMessages[group.id, default: []].allSatisfy { $0.questionReplyTo == nil })
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func questionCardsRenderInSevenLanguagesAndBothAppearances(language: String) async throws {
        let raw = try #require(try JSONSerialization.jsonObject(with: Data(appQuestionJSON.utf8)) as? [String: Any])
        let question = try AgentQuestion.parse(JSONSerialization.data(withJSONObject: try #require(raw["widget"])))
        let card = GroupQuestion(question: question, accountID: "local", memberIDs: [UUID()])
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for state in ["pending", "answered", "dismissed", "retired"] {
            var displayed = card
            if state == "answered" { displayed.answer = .option(0) }
            if state == "dismissed" { displayed.answer = .dismissed }
            if state == "retired" { displayed.retired = true }
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        for key in ["Waiting for your answer", "Your answer", "Send answer", "Answered", "Question unavailable",
                                    "Question dismissed without an answer.", "Answers do not approve tool access. Do not enter passwords or API keys."] {
                            #expect(FiliconLocalization.string(key) != key)
                        }
                    }
                    let host = NSHostingView(rootView: GroupQuestionCard(card: displayed, enabled: true, onAnswer: { _ in })
                        .padding(16).frame(width: 380).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let size = host.fittingSize
                    #expect(size.height > 100 && size.height < 780)
                    expectNoDifference(size.width, 380)
                    host.frame = .init(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "question-\(language)-\(state)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }
}
