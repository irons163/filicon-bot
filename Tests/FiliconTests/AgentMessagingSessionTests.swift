import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconChannels
import FiliconDomain
import FiliconProviderKit

private struct MessagingProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "messaging-test", displayName: "Messaging fixture", requiresAPIKey: false)
    let run: @Sendable (InferenceRequest, @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async throws -> String
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.textDelta(try await run(request, executeTool)))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor MessagingProbe {
    var requests: [InferenceRequest] = []
    var authorizations: [(UUID, UUID, String)] = []
    var messages: [RoomMessage] = []
    var contexts: [ToolContext] = []
    var peerMessages: [(AgentMessageSource, RoomMessage)] = []
    var reactionTool: AgentMessageReactionTool?
    var reactionContext: ToolContext?
    var reactionTargets: [UUID] = []
    func reaction(_ tool: AgentMessageReactionTool, context: ToolContext) { reactionTool = tool; reactionContext = context }
    func react(_ target: UUID) -> Bool { reactionTargets.append(target); return true }
    func request(_ value: InferenceRequest) -> Int { requests.append(value); return requests.count }
    func authorize(_ sender: AgentProfile, _ recipient: AgentProfile, _ text: String) { authorizations.append((sender.id, recipient.id, text)) }
    func update(_ message: RoomMessage) { messages.append(message) }
    func context(_ value: ToolContext) { contexts.append(value) }
    func peer(_ source: AgentMessageSource, _ value: RoomMessage) { peerMessages.append((source, value)) }
}

private struct MailboxVoiceProvider: AIProvider {
    let mode: String
    var descriptor: ProviderDescriptor {
        .init(id: "messaging-test", displayName: "Voice fixture", requiresAPIKey: false,
              supportsToolCalling: mode != "text-only")
    }
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { continuation in
            do {
                if !["text-only", "silent", "unconfigured"].contains(mode), request.toolExchanges.isEmpty {
                    #expect(request.tools.contains { $0.name == "SendMessage" && $0.description?.contains("only voice") == true })
                    let call = try NormalizedToolCall(id: "voice", name: mode == "none" ? "fixture_read" : "SendMessage",
                        argumentsJSON: Data((mode == "none" ? "{}" : mode == "failed" ? #"{"text":""}"# : #"{"text":"Published result"}"#).utf8))
                    continuation.yield(.textDelta("PRIVATE INTERMEDIATE DRAFT"))
                    continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                    continuation.yield(.toolCallCompleted(call))
                    continuation.yield(.completed(.toolUse))
                } else {
                    continuation.yield(.textDelta(["text-only", "unconfigured"].contains(mode) ? "Plain model answer" : "PRIVATE FINAL DRAFT"))
                    continuation.yield(.completed(.stop))
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
}

private struct MessagingReadTool: ToolExecutor {
    let probe: MessagingProbe
    let descriptor = ToolDescriptor(name: "fixture_read", inputSchema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        await probe.context(context)
        return .init(callID: call.id, content: [.text("actual host result")])
    }
}

private struct MessagingInterruptedRemoteTool: ToolExecutor {
    let probe: MessagingProbe
    let descriptor = ToolDescriptor(name: "fixture_remote", inputSchema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        await probe.context(context)
        do { try await Task.sleep(for: .seconds(10)) }
        catch { throw ToolRemoteOutcomeUnknown() }
        Issue.record("Remote fixture was not cancelled")
        return .init(callID: call.id, content: [.text("unexpected")])
    }
}

private func sendCall(_ target: UUID, _ text: String = "Review the layout", id: ToolCallID = "send") throws -> NormalizedToolCall {
    try .init(id: id, name: "SendToAgent", argumentsJSON: JSONEncoder().encode(["recipientID": target.uuidString, "message": text]))
}

private func prioritySendCall(_ target: UUID, _ text: String, id: ToolCallID = "urgent") throws -> NormalizedToolCall {
    struct Payload: Encodable { let recipientID: UUID; let message: String; let priority = true }
    return try .init(id: id, name: "SendToAgent", argumentsJSON: JSONEncoder().encode(Payload(recipientID: target, message: text)))
}

@Suite("SendToAgent messaging session", .timeLimit(.minutes(1)))
struct AgentMessagingSessionTests {
    @Test(arguments: ["sender", "recipient", "unrelated"])
    func externalPersonaCycleDuringApprovalCannotQueuePeerMessage(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: f.coordinator,
            authorize: { sender, recipient, _, _, _ in
                if mode == "unrelated" { _ = try await other.create(name: "Other") }
                else {
                    let original = mode == "sender" ? sender : recipient
                    var changed = original; changed.instructions = "Temporary external change"
                    try await other.update(changed); try await other.update(original)
                }
            })
        let result: NormalizedToolResult?
        do { result = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin)) }
        catch { result = nil }
        if mode == "unrelated" { #expect(result?.isError == false) }
        else { #expect(result == nil || result?.isError == true) }
        let messages = await f.messenger.allMessages()
        #expect(messages.count == (mode == "unrelated" ? 1 : 0))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient", "unrelated"])
    func externalPersonaCycleDuringApprovalCannotPostToGroup(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let groups = try GroupService(agents: f.agents, storeURL: f.root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [f.sender.id, f.recipient.id])
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: f.coordinator, groups: groups,
            authorizeGroup: { sender, _, _, _, _ in
                if mode == "unrelated" { _ = try await other.create(name: "Other") }
                else {
                    let original = mode == "sender" ? sender : f.recipient
                    var changed = original; changed.instructions = "Temporary external change"
                    try await other.update(changed); try await other.update(original)
                }
            }, postGroup: { dispatch, lifetime in
                try await groups.postAgentMessage(dispatch.message, audience: dispatch.audience, lifetime: lifetime)
            }, runGroup: { _, _ in })
        let result: NormalizedToolResult?
        do { result = try await session.tool(for: f.sender.id).execute(sendCall(group.id), context: .init(conversationID: f.origin)) }
        catch { result = nil }
        if mode == "unrelated" { #expect(result?.isError == false) }
        else { #expect(result == nil || result?.isError == true) }
        let messages = await groups.messages(groupID: group.id)
        #expect(messages.count == (mode == "unrelated" ? 1 : 0))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient", "unrelated"])
    func queuedPeerWakeRejectsExternalPersonaCycle(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            return "PASS"
        })
        let queued = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        #expect(!queued.isError)
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else {
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
        }
        try? await session.drain()
        let requests = await f.probe.requests, messages = await f.messenger.allMessages()
        #expect(requests.count == (mode == "unrelated" ? 1 : 0))
        #expect(messages.first?.delivery?.state == (mode == "unrelated" ? .completed : .cancelled))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient", "unrelated"], [false, true])
    func humanMailboxWakeRejectsExternalPersonaCycle(mode: String, question: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { request, execute in
            let count = await f.probe.request(request)
            if question && count == 1 {
                let widget = #"{"type":"widget","widget":{"prompt":"Choose","options":[{"label":"A"},{"label":"B"}]}}"#
                _ = try await execute(.init(id: "question", name: "SendMessage", argumentsJSON: Data(widget.utf8)))
            }
            return "PASS"
        })
        let session: AgentMessagingSession
        if question {
            let first = f.session(questions: true)
            try await first.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Choose")
            try await first.drain(); try await first.close()
            let incoming = try #require(await f.messenger.allMessages().first)
            let publication = try #require(incoming.delivery?.publications?.first)
            session = f.session(questions: true)
            try await session.enqueueQuestionAnswer(incomingID: incoming.id, publicationID: publication.id, answer: .option(0))
        } else {
            session = f.session()
            try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Review")
        }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else {
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
        }
        try? await session.drain()
        let requests = await f.probe.requests, messages = await f.messenger.allMessages()
        #expect(requests.count == (question ? 1 : 0) + (mode == "unrelated" ? 1 : 0))
        #expect(messages.last?.delivery?.state == (mode == "unrelated" ? .completed : .cancelled))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient", "unrelated"], [false, true])
    func credentialMailboxWakeRejectsExternalPersonaCycle(mode: String, provided: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            return "PASS"
        })
        let incoming = AgentMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Connect",
            delivery: .init(chainID: UUID(), originConversationID: f.origin))
        try await f.messenger.send(incoming)
        try await f.messenger.updateDelivery(id: incoming.id, state: .running)
        let request = try AgentSecretRequest.parse(Data(#"{"label":"Bot token","connector":"slack","field":"token"}"#.utf8))
        let connectionID = UUID()
        let publication = try await f.messenger.publishSecretRequest(request, replyingTo: incoming.id, accountID: "local",
            originID: f.origin, connectionID: connectionID, lifetime: .init())
        try await f.messenger.updateDelivery(id: incoming.id, state: .completed)
        let connection = ChannelConnection(id: connectionID, connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/\(connectionID)", agentID: f.recipient.id,
            authKind: .botToken, accountID: "remote", ownerAccountID: "local")
        let destination = try AgentSecretRequestDestination.resolve(request, accountID: "local", agentID: f.recipient.id,
            conversationID: f.origin, connections: [connection])
        let submission = AgentSecretSubmission(id: publication.id, destination: destination)
        if provided {
            let channels = try ChannelService(storeURL: f.root.appending(path: "channels.json"))
            try await channels.saveConnection(connection)
            _ = try await submission.submit(AgentSecretValue("FAKE-NOT-A-KEY"), accountID: "local", agentID: f.recipient.id,
                conversationID: f.origin, channels: channels, write: { _, _ in })
        }
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents, messenger: f.messenger,
            registry: f.registry, coordinator: f.coordinator,
            publishSecret: { _, _, _, _ in throw AgentSecretRequestError.unavailable })
        try await session.enqueueSecretResponse(incomingID: incoming.id, submission: submission, provided: provided)
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else {
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
        }
        try? await session.drain()
        #expect(await f.probe.requests.count == (mode == "unrelated" ? 1 : 0))
        let messages = await f.messenger.allMessages()
        #expect(messages.first?.delivery?.publications?.first?.secretRequest?.state == (provided ? .stored : .dismissed))
        #expect(messages.last?.delivery?.state == (mode == "unrelated" ? .completed : .cancelled))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient"])
    func humanMailboxPublicationRejectsPersonaCycleDuringInference(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        await f.registry.register(MessagingProvider { _, execute in
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
            _ = try await execute(.init(id: "late", name: "SendMessage", argumentsJSON: Data(#"{"text":"LATE HUMAN WAKE PUBLICATION"}"#.utf8)))
            return "LATE PRIVATE OUTPUT"
        })
        let session = f.session(questions: true)
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Review")
        try? await session.drain()
        let message = try #require(await f.messenger.allMessages().first)
        #expect(message.delivery?.state == .cancelled)
        #expect(message.delivery?.publications?.contains { $0.text == "LATE HUMAN WAKE PUBLICATION" } != true)
        #expect(message.delivery?.response?.contains("LATE PRIVATE OUTPUT") != true)
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient"], [false, true])
    func humanMailboxPublicPersonaChangeRespectsAdmission(mode: String, duringInference: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let original = mode == "sender" ? f.sender : f.recipient
        let change: @Sendable () async throws -> Void = {
            var changed = original; changed.summary = "Temporary public summary"
            try await other.update(changed); try await other.update(original)
        }
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            if duringInference { try await change() }
            return "PASS"
        })
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Review")
        if !duringInference { try await change() }
        try? await session.drain()
        #expect(await f.probe.requests.count == (duringInference ? 1 : 0))
        #expect(await f.messenger.allMessages().first?.delivery?.state == (duringInference ? .completed : .cancelled))
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient", "unrelated"])
    func queuedGroupWakeRejectsExternalPersonaCycle(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let groups = try GroupService(agents: f.agents, storeURL: f.root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [f.sender.id, f.recipient.id])
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: f.coordinator, groups: groups,
            authorizeGroup: { _, _, _, _, _ in },
            postGroup: { dispatch, lifetime in
                try await groups.postAgentMessage(dispatch.message, audience: dispatch.audience, lifetime: lifetime)
            }, runGroup: { dispatch, _ in await f.probe.update(dispatch.message) })
        let result = try await session.tool(for: f.sender.id).execute(sendCall(group.id), context: .init(conversationID: f.origin))
        #expect(!result.isError)
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else {
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
        }
        try? await session.drain()
        #expect(await f.probe.messages.count == (mode == "unrelated" ? 1 : 0))
        #expect(await groups.messages(groupID: group.id).count == 1)
        try await session.close()
    }

    @Test(arguments: ["sender", "recipient"])
    func peerPublicationRejectsExternalPersonaCycleDuringInference(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        await f.registry.register(MessagingProvider { _, execute in
            let original = mode == "sender" ? f.sender : f.recipient
            var changed = original; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(original)
            _ = try await execute(.init(id: "late", name: "SendMessage", argumentsJSON: Data(#"{"text":"LATE PEER PUBLICATION"}"#.utf8)))
            return "LATE PRIVATE OUTPUT"
        })
        let session = f.session()
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try? await session.drain()
        let messages = await f.messenger.allMessages()
        #expect(messages.count == 1)
        #expect(messages.first?.delivery?.state == .cancelled)
        #expect(messages.first?.delivery?.publications?.contains { $0.text == "LATE PEER PUBLICATION" } != true)
        #expect(messages.first?.delivery?.response?.contains("LATE PRIVATE OUTPUT") != true)
        try await session.close()
    }

    @Test func nativeMailboxCommitReturnsReceiptAndRejectsClosedWrites() throws {
        let lifetime = AgentPublicationLifetime()
        var values: [String] = []
        let receipt = try lifetime.withValidPublication {
            values.append("committed")
            return "durable receipt"
        }
        expectNoDifference(receipt, "durable receipt")
        expectNoDifference(values, ["committed"])
        #expect(throws: ProviderError.self) {
            try lifetime.withValidPublication { throw ProviderError.invalidResponse }
        }
        try lifetime.check()
        lifetime.close()
        #expect(throws: CancellationError.self) {
            try lifetime.withValidPublication { values.append("late") }
        }
        expectNoDifference(values, ["committed"])
    }

    @Test func nativeMailboxFactoryLifetimeCheckCannotReviveAfterClose() throws {
        let lifetime = AgentPublicationLifetime()
        try lifetime.check()
        lifetime.close()
        #expect(throws: CancellationError.self) { try lifetime.check() }
        lifetime.close()
        #expect(throws: CancellationError.self) { try lifetime.check() }
    }

    @Test(arguments: [false, true])
    func mailboxAcquiresReactionOnlyFromExplicitHostAndClosesAfterDelivery(available: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let destination = UUID(uuidString: "00000000-0000-0000-0000-000000000081")!
        let target = UUID(uuidString: "00000000-0000-0000-0000-000000000082")!
        var chat = Conversation(id: destination, title: "Recipient", messages: [
            .init(id: target, role: .user, text: "Recipient public human excerpt", createdAt: Date(timeIntervalSince1970: 1_000))])
        DirectMessageAddressing.assignMissing(in: &chat)
        let directory = DirectReactionDirectory(conversation: chat, historyComplete: true)
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: f.coordinator,
            mailboxReactionFactory: { incoming, profile, context, _, lifetime, _ in
                expectNoDifference(incoming.recipientID, f.recipient.id)
                expectNoDifference(profile.id, f.recipient.id)
                expectNoDifference(context.conversationID, f.origin)
                try lifetime.check()
                guard available else { return nil }
                let tool = AgentMessageReactionTool(context: context, directory: directory,
                    destinationConversationID: destination, validate: { try lifetime.check() },
                    react: { id, _ in try lifetime.check(); return await f.probe.react(id) })
                await f.probe.reaction(tool, context: context)
                return tool
            }, authorize: { _, _, _, _, _ in })
        await f.registry.register(MessagingProvider { request, execute in
            #expect(request.conversationID != f.origin)
            expectNoDifference(request.tools.contains { $0.name == "ReactToMessage" }, available)
            #expect(request.messages.contains { $0.role == .assistant && $0.text.contains("Incoming peer message") })
            if available {
                let result = try await execute(.init(id: "tap", name: "ReactToMessage",
                    argumentsJSON: Data(#"{"message_address":"t0u","emoji":"👍"}"#.utf8)))
                #expect(!result.isError)
            }
            return "PRIVATE_REACTION_DRAFT"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try await session.drain()
        let targets = await f.probe.reactionTargets
        expectNoDifference(targets, available ? [target] : [])
        let deliveries = await f.messenger.allMessages()
        expectNoDifference(deliveries.count, 1)
        expectNoDifference(deliveries.first?.delivery?.state, .completed)
        #expect(deliveries.first?.delivery?.publications?.isEmpty != false)
        if available {
            let tool = try #require(await f.probe.reactionTool)
            let context = try #require(await f.probe.reactionContext)
            await #expect(throws: CancellationError.self) { try await tool.runtimeContext(for: context) }
        }
    }

    @Test(arguments: ["duplicate", "author", "scope"])
    func recoveryTranscriptRejectsAmbiguousOrMisattributedStoredRecords(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let binding = DirectConversationAgentBinding(accountID: "local", agentID: f.sender.id)
        let incoming = AgentMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Review",
            delivery: .init(chainID: UUID(), originConversationID: f.origin, directOriginBinding: binding))
        try await f.messenger.send(incoming)
        try await f.messenger.updateDelivery(id: incoming.id, state: .running)
        _ = try await f.messenger.publish(.init(groupID: f.origin, senderID: f.recipient.id, text: "Reviewed"),
            replyingTo: incoming.id, lifetime: .init())
        try await f.messenger.updateDelivery(id: incoming.id, state: .completed)
        let url = f.root.appending(path: "messages.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var messages = try #require(json["messages"] as? [[String: Any]])
        if mode == "duplicate" { messages.append(messages[0]) }
        else {
            var delivery = try #require(messages[0]["delivery"] as? [String: Any])
            var reports = try #require(delivery["publications"] as? [[String: Any]])
            reports[0][mode == "author" ? "senderID" : "groupID"] = UUID().uuidString
            delivery["publications"] = reports
            messages[0]["delivery"] = delivery
        }
        json["messages"] = messages
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
        let restored = try AgentMessenger(service: f.agents, storeURL: url)
        let entries = try await restored.directPeerTranscript(originID: f.origin, binding: binding)
        expectNoDifference(entries.map(\.message.text), mode == "duplicate" ? [] : ["Review"])
    }

    @Test(arguments: ["completed", "failed", "cancelled", "not-started", "running", "legacy", "account", "origin", "agent", "human", "plain"])
    func recoveryTranscriptRequiresSettledStartedDirectOrigin(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let binding = DirectConversationAgentBinding(accountID: "local", agentID: f.sender.id)
        let incoming = AgentMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Review",
            createdAt: at, delivery: .init(chainID: UUID(), originConversationID: f.origin,
                directOriginBinding: mode == "legacy" ? nil : binding))
        if mode == "human" {
            try await f.messenger.sendUserMessage(incoming, accountID: "local", lifetime: .init())
        } else { try await f.messenger.send(incoming) }
        let report = RoomMessage(groupID: f.origin, senderID: f.recipient.id, text: "Reviewed", createdAt: at)
        if mode != "not-started" {
            try await f.messenger.updateDelivery(id: incoming.id, state: .running, at: at)
            if mode != "plain" { _ = try await f.messenger.publish(report, replyingTo: incoming.id, lifetime: .init()) }
        }
        if mode != "running" {
            try await f.messenger.updateDelivery(id: incoming.id,
                state: mode == "failed" ? .failed : ["cancelled", "not-started"].contains(mode) ? .cancelled : .completed,
                response: "Reviewed", finalPublication: mode == "plain" ? report : nil)
        }
        let bytesBefore = try Data(contentsOf: f.root.appending(path: "messages.json"))
        let selected = DirectConversationAgentBinding(accountID: mode == "account" ? "other" : "local",
            agentID: mode == "agent" ? f.recipient.id : f.sender.id)
        let origin = mode == "origin" ? UUID() : f.origin
        let entries = try await f.messenger.directPeerTranscript(originID: origin, binding: selected)
        let included = ["completed", "failed", "cancelled", "plain"].contains(mode)
        expectNoDifference(entries.map(\.message.text), included ? ["Review", "Reviewed"] : [])
        expectNoDifference(entries.map(\.source.kind), included ? [.incoming, .publication] : [])
        expectNoDifference(entries.map(\.source.authorAgentID), included ? [f.sender.id, f.recipient.id] : [])
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "messages.json")), bytesBefore)
        if mode != "running" {
            let reopened = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
            let restored = try await reopened.directPeerTranscript(originID: origin, binding: selected)
            expectNoDifference(restored, entries)
        }
    }

    @Test(arguments: ["local", "other", "", " "])
    func directOriginRejectsMismatchedAccountAndHumanMailboxInput(account: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: f.coordinator,
            directOriginBinding: .init(accountID: account, agentID: f.sender.id),
            authorize: { _, _, _, _, _ in })
        await #expect(throws: AgentMessagingError.scopeMismatch) {
            try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Human mailbox input")
        }
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages, [])
        let call = try sendCall(f.recipient.id)
        if account == "local" {
            let receipt = try await session.tool(for: f.sender.id).execute(call, context: .init(conversationID: f.origin))
            #expect(!receipt.isError)
            let saved = try #require(await f.messenger.allMessages().first)
            expectNoDifference(saved.delivery?.directOriginBinding, .init(accountID: account, agentID: f.sender.id))
        } else {
            await #expect(throws: AgentMessagingError.scopeMismatch) {
                _ = try await session.tool(for: f.sender.id).execute(call, context: .init(conversationID: f.origin))
            }
            let after = await f.messenger.allMessages()
            expectNoDifference(after, [])
        }
        try await session.close()
    }

    @Test func directOriginRoundTripAndLegacyAbsence() throws {
        let chain = UUID(), origin = UUID(), agent = UUID()
        let binding = DirectConversationAgentBinding(accountID: "account-A", agentID: agent)
        let delivery = AgentMessageDelivery(chainID: chain, originConversationID: origin, directOriginBinding: binding)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        expectNoDifference(try decoder.decode(AgentMessageDelivery.self, from: encoder.encode(delivery)), delivery)
        // Old records have neither a direct origin nor a canonical final report.
        let legacy = try JSONSerialization.data(withJSONObject: ["chainID": chain.uuidString,
            "originConversationID": origin.uuidString, "state": "completed", "response": "Old report"])
        let old = try decoder.decode(AgentMessageDelivery.self, from: legacy)
        expectNoDifference(old.directOriginBinding, nil)
        expectNoDifference(old.finalPublication, nil)
        expectNoDifference(old.response, "Old report")
    }

    @Test(arguments: ["valid", "author", "scope", "identity", "text", "pending", "unreviewed-file", "unreviewed-remote"])
    func finalReceiptIsAtomicAndPreservesFullText(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let incoming = AgentMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Report",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            delivery: .init(chainID: UUID(), originConversationID: f.origin))
        try await f.messenger.send(incoming)
        try await f.messenger.updateDelivery(id: incoming.id, state: .running, at: Date(timeIntervalSince1970: 1_700_000_000))
        let before = await f.messenger.allMessages()
        let text = String(repeating: "Full report. ", count: 1_000)
        var report = RoomMessage(id: mode == "identity" ? incoming.id : UUID(),
            groupID: mode == "scope" ? UUID() : f.origin,
            senderID: mode == "author" ? f.sender.id : f.recipient.id,
            text: mode == "text" ? "Different text" : text,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        if mode == "unreviewed-file" {
            report.files = [.init(id: String(repeating: "a", count: 64), filename: "report.txt",
                mimeType: "text/plain", byteCount: 12, kind: .document)]
        }
        if mode == "unreviewed-remote" {
            var encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
            encoded["remoteAttachment"] = ["url": "https://example.com/report.pdf"]
            report = try JSONDecoder().decode(RoomMessage.self, from: JSONSerialization.data(withJSONObject: encoded))
            var raw = report
            raw.text = "Report"
            await #expect(throws: AgentPublicationError.invalid) {
                try await f.messenger.publish(raw, replyingTo: incoming.id, lifetime: AgentPublicationLifetime())
            }
        }
        if mode == "valid" {
            try await f.messenger.updateDelivery(id: incoming.id, state: .completed, response: text, finalPublication: report)
            let saved = try #require(await f.messenger.allMessages().first)
            expectNoDifference(saved.delivery?.finalPublication, report)
            expectNoDifference(saved.delivery?.response, String(text.prefix(8_000)))
            let restored = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
            let reopened = await restored.allMessages().first
            expectNoDifference(reopened, saved)
        } else {
            await #expect(throws: AgentPublicationError.invalid) {
                try await f.messenger.updateDelivery(id: incoming.id, state: mode == "pending" ? .running : .completed,
                    response: text, finalPublication: report)
            }
            let after = await f.messenger.allMessages()
            expectNoDifference(after, before)
        }
    }

    @Test func textOnlyProjectionFailurePreservesDurableIdentity() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MailboxVoiceProvider(mode: "text-only"))
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Report")
        try await session.drain(onPeerMessage: { source, message in
            await f.probe.peer(source, message)
            if source.kind == .publication { throw AgentMessagingError.scopeMismatch }
        })
        let saved = try #require(await f.messenger.allMessages().first)
        let report = try #require(saved.delivery?.finalPublication)
        expectNoDifference(saved.delivery?.state, .completed)
        expectNoDifference(report.text, "Plain model answer")
        let projected = await f.probe.peerMessages.last?.1
        expectNoDifference(report, projected)
        let restored = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
        let reopened = await restored.allMessages().first
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let persisted = try decoder.decode(AgentMessage.self, from: encoder.encode(saved))
        expectNoDifference(reopened, persisted)
        try await session.drain(onPeerMessage: { _, _ in Issue.record("Must not rerun completed provider") })
        let again = await f.messenger.allMessages().first
        expectNoDifference(again, saved)
        try await session.close()
    }

    @Test(arguments: [AgentMessageSource.Kind.incoming, .publication])
    func peerProjectionFailureDoesNotRepublishCanonicalReceipt(kind: AgentMessageSource.Kind) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MailboxVoiceProvider(mode: "published"))
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Report")
        try await session.drain(onPeerMessage: { source, message in
            await f.probe.peer(source, message)
            if source.kind == kind { throw AgentMessagingError.scopeMismatch }
        })
        let saved = try #require(await f.messenger.allMessages().first)
        expectNoDifference(saved.delivery?.state, .failed)
        expectNoDifference(saved.delivery?.publications?.count ?? 0, kind == .incoming ? 0 : 1)
        let peers = await f.probe.peerMessages
        expectNoDifference(peers.count, kind == .incoming ? 1 : 2)
        // Draining again never invokes either callback or repeats SendMessage.
        try await session.drain(onPeerMessage: { _, _ in Issue.record("Repeated projection") })
        let again = try #require(await f.messenger.allMessages().first)
        expectNoDifference(again, saved)
        try await session.close()
    }

    @Test(arguments: [false, true], [false, true])
    func unknownRemoteOutcomeSurvivesMailboxPublicationAndReload(published: Bool, unsaved: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, execute in
            if published {
                let result = try await execute(.init(id: "publication", name: "SendMessage",
                    argumentsJSON: Data(#"{"text":"Already published"}"#.utf8)))
                #expect(!result.isError)
            }
            throw ToolRemoteOutcomeUnknown(finalStateUnsaved: unsaved)
        })
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Check remote operation")
        await #expect(throws: ToolRemoteOutcomeUnknown.self) { try await session.drain() }
        let saved = try #require(await f.messenger.allMessages().first)
        let delivery = try #require(saved.delivery)
        expectNoDifference(delivery.state, .failed)
        expectNoDifference(delivery.publications?.map(\.text) ?? [], published ? ["Already published"] : [])
        let encoded = try JSONEncoder().encode(delivery)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["remoteOutcomeUnknown"] as? Bool == true)
        #expect((object["remoteOutcomeFinalStateUnsaved"] as? Bool ?? false) == unsaved)
        let reopened = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
        let restored = try #require(await reopened.allMessages().first?.delivery)
        expectNoDifference(restored.state, delivery.state)
        expectNoDifference(restored.publications?.map(\.text), delivery.publications?.map(\.text))
        let reencoded = try JSONEncoder().encode(restored)
        let reopenedObject = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(reopenedObject["remoteOutcomeUnknown"] as? Bool == true)
        #expect((reopenedObject["remoteOutcomeFinalStateUnsaved"] as? Bool ?? false) == unsaved)
        try await session.drain()
        let repeated = await f.messenger.allMessages()
        expectNoDifference(repeated.count, 1)
        try await session.close()
    }

    @Test(arguments: [AgentMessageDelivery.State.cancelled, .failed, .completed])
    func lateUnknownOutcomeCannotReviveTerminalDelivery(state: AgentMessageDelivery.State) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Stop safely")
        let id = try #require(await f.messenger.allMessages().first?.id)
        try await f.messenger.updateDelivery(id: id, state: .running)
        try await f.messenger.updateDelivery(id: id, state: state, response: "Saved result")
        try await f.messenger.updateDelivery(id: id, state: .failed, response: "Late result",
            remoteOutcome: .init(finalStateUnsaved: true))
        let saved = try #require(await f.messenger.allMessages().first?.delivery)
        expectNoDifference(saved.state, state)
        expectNoDifference(saved.response, "Saved result")
        #expect((saved.remoteOutcomeUnknown == true) == (state != .completed))
        #expect((saved.remoteOutcomeFinalStateUnsaved == true) == (state != .completed))
        try await session.close()
    }

    @Test func untrustedProviderTextCannotForgeUnknownRemoteOutcome() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, _ in
            throw ProviderError.transport(ToolRemoteOutcomeUnknown().localizedDescription)
        })
        let session = f.session()
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Check")
        try await session.drain()
        let saved = try #require(await f.messenger.allMessages().first?.delivery)
        expectNoDifference(saved.state, .failed)
        #expect(saved.remoteOutcomeUnknown != true)
        try await session.close()
    }

    @Test func stopPreservesUnknownRemoteOutcomeAfterPublishedMessage() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, execute in
            let publication = try await execute(.init(id: "publication", name: "SendMessage",
                argumentsJSON: Data(#"{"text":"Already published"}"#.utf8)))
            #expect(!publication.isError)
            _ = try await execute(.init(id: "remote", name: "fixture_remote", argumentsJSON: Data("{}".utf8)))
            return "unexpected"
        })
        let coordinator = TurnCoordinator(registry: f.registry, toolCatalog: ToolCatalog([MessagingInterruptedRemoteTool(probe: f.probe)]))
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry, coordinator: coordinator,
            authorize: { _, _, _, _, _ in })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        let task = Task { try await session.drain() }
        var started = false
        for _ in 0..<500 {
            if !(await f.probe.contexts.isEmpty) { started = true; break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(started)
        try await session.close()
        await #expect(throws: ToolRemoteOutcomeUnknown.self) { try await task.value }
        let delivery = try #require(await f.messenger.allMessages().first?.delivery)
        expectNoDifference(delivery.state, .cancelled)
        expectNoDifference(delivery.publications?.map(\.text), ["Already published"])
        #expect(delivery.remoteOutcomeUnknown == true)
    }

    @Test(arguments: ["none", "silent", "published", "failed", "text-only", "unconfigured"])
    func onlyExplicitPublicationsReachMailboxAndProjection(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MailboxVoiceProvider(mode: mode))
        let contextURL = f.root.appending(path: "private-context.json")
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents,
            messenger: f.messenger, registry: f.registry,
            coordinator: mode == "unconfigured" ? TurnCoordinator(registry: f.registry) : f.coordinator,
            conversations: try AgentConversationStore(url: contextURL),
            authorizePublication: { _, _, _, _, _ in })
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Report the result")
        try await session.drain(onUpdate: { await f.probe.update($0) }, onPeerMessage: { source, message in
            await f.probe.peer(source, message)
        })
        try await session.close()
        let saved = await f.messenger.allMessages(), projected = await f.probe.messages
        let delivery = try #require(saved.first?.delivery)
        expectNoDifference(delivery.state, .completed)
        let usesPlainText = ["text-only", "unconfigured"].contains(mode)
        let peers = await f.probe.peerMessages
        expectNoDifference(peers.count, usesPlainText || mode == "published" ? 2 : 1)
        expectNoDifference(peers.first?.0.kind, .incoming)
        expectNoDifference(peers.first?.0.authorAgentID, f.sender.id)
        expectNoDifference(peers.first?.1.text, "Report the result")
        for (source, message) in peers {
            expectNoDifference(source.accountID, "local")
            expectNoDifference(source.originConversationID, f.origin)
            expectNoDifference(source.deliveryID, saved.first?.id)
            expectNoDifference(source.recipientAgentID, f.recipient.id)
            expectNoDifference(source.authorAgentID, message.senderID)
            #expect(!message.text.contains("PRIVATE"))
            expectNoDifference(message.shortAddress, nil)
        }
        if peers.count == 2 {
            expectNoDifference(peers.last?.0.kind, .publication)
            expectNoDifference(peers.last?.0.authorAgentID, f.recipient.id)
            expectNoDifference(peers.last?.1.text, usesPlainText ? "Plain model answer" : "Published result")
            if mode == "published" { expectNoDifference(peers.last?.1.id, delivery.publications?.first?.id) }
        }
        expectNoDifference(delivery.response, usesPlainText ? "Plain model answer" : mode == "published" ? "Published result" : "")
        expectNoDifference(delivery.publications?.map(\.text) ?? [], mode == "published" ? ["Published result"] : [])
        expectNoDifference(delivery.finalPublication, usesPlainText ? peers.last?.1 : nil)
        #expect(!projected.contains { $0.text.contains("PRIVATE") })
        #expect(!String(decoding: try Data(contentsOf: f.root.appending(path: "messages.json")), as: UTF8.self).contains("PRIVATE"))
        #expect(!String(decoding: try Data(contentsOf: contextURL), as: UTF8.self).contains("PRIVATE"))
        if usesPlainText { #expect(projected.contains { $0.text == "Plain model answer" }) }
        else if mode == "silent" { #expect(projected.allSatisfy { $0.text.isEmpty && $0.toolActivities.isEmpty }) }
        else { #expect(projected.contains { !$0.toolActivities.isEmpty && $0.text.isEmpty }) }
    }

    @Test(arguments: [false, true]) func groupCloudReferenceAdaptersPreserveScope(background: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let groups = try GroupService(agents: f.agents, storeURL: f.root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Fixture", memberIDs: [f.sender.id])
        let input = try await groups.postUserMessage("Existing reference", groupID: group.id)
        let destination = group.id, origin = background ? f.origin : group.id
        let session = AgentMessagingSession(originConversationID: origin, agents: f.agents, messenger: f.messenger,
            registry: f.registry, coordinator: f.coordinator, groups: groups)
        let publish: @Sendable (GroupAgentPublication) async throws -> RoomMessage? = { value in
            expectNoDifference(value.cursorAgent?.bcID, "bc-fixture")
            expectNoDifference(value.replyToMessageID, input.id)
            #expect(value.lifetime != nil)
            var saved = RoomMessage(groupID: destination, senderID: f.sender.id, text: value.text)
            saved.cursorAgent = value.cursorAgent; saved.replyToMessageID = value.replyToMessageID
            await f.probe.update(saved)
            return saved
        }
        let tool: AgentUserMessageTool
        if background {
            tool = try await session.savedBackgroundGroupPublisher(for: f.sender.id, groupID: destination,
                memberIDs: [f.sender.id], replyHistory: [input], publish: publish)
        } else {
            tool = try await session.savedGroupPublisher(for: f.sender.id, userMessageID: input.id,
                replyHistory: [input], questionAccountID: nil, memberIDs: [f.sender.id], publish: publish)
        }
        let request = try NormalizedToolCall(id: "cloud", name: "SendMessage", argumentsJSON:
            JSONEncoder().encode(["type": "cursor-agent", "bcId": "bc-fixture", "reply_to": input.id.uuidString]))
        #expect(try await !tool.execute(request, context: .init(conversationID: origin)).isError)
        let saved = await f.probe.messages
        expectNoDifference(saved.count, 1)
        expectNoDifference(saved.first?.groupID, destination)
        try await session.close()
    }
    @Test(arguments: [true, false]) func cloudReferenceEntryIsHostGatedAndPersists(enabled: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, execute in
            let result = try await execute(.init(id: "cloud", name: "SendMessage",
                argumentsJSON: Data(#"{"type":"cursor-agent","bcId":"bc-fixture"}"#.utf8)))
            expectNoDifference(result.isError, !enabled)
            return "Done"
        })
        let session = f.session(questions: enabled)
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Reference existing cloud agent")
        try await session.drain(onUpdate: { await f.probe.update($0) })
        try await session.close()
        let history = await f.messenger.allMessages()
        expectNoDifference(history.first?.delivery?.publications?.first?.cursorAgent?.bcID, enabled ? "bc-fixture" : nil)
        let projected = await f.probe.messages
        expectNoDifference(projected.contains { $0.cursorAgent?.bcID == "bc-fixture" }, enabled)
    }
    private struct Fixture {
        let root: URL
        let agents: AgentService
        let messenger: AgentMessenger
        let sender: AgentProfile
        let recipient: AgentProfile
        let registry: ProviderRegistry
        let coordinator: TurnCoordinator
        let probe: MessagingProbe
        let origin = UUID()
        func session(approve: Bool = true, timeout: Duration = .seconds(10), management: AgentManagementSession? = nil,
                     questions: Bool = false, binding: DirectConversationAgentBinding? = nil) -> AgentMessagingSession {
            AgentMessagingSession(originConversationID: origin, agents: agents, messenger: messenger,
                registry: registry, coordinator: coordinator, turnTimeout: timeout,
                management: management,
                directOriginBinding: binding,
                supportsMailboxQuestions: questions,
                authorize: { sender, recipient, text, _, _ in
                    await probe.authorize(sender, recipient, text)
                    if !approve { throw AgentMessagingError.approvalRequired }
                })
        }
    }

    @Test(arguments: [false, true]) func mailboxCanReplyToItsOwnSavedPublicationInTheSameTurn(shortAddress: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, execute in
            let first = try NormalizedToolCall(id: "first", name: "SendMessage", argumentsJSON: Data(#"{"text":"Progress"}"#.utf8))
            let receipt = try await execute(first)
            #expect(!receipt.isError)
            let input = try #require(await f.messenger.allMessages().first)
            let saved = try #require(input.delivery?.publications?.first)
            let resultText = receipt.content.compactMap { if case .text(let text) = $0 { return text }; return nil }.joined()
            #expect(resultText.contains(saved.id.uuidString))
            #expect(resultText.contains("t0s0"))
            #expect(resultText.contains("sand-msg"))
            let second = try NormalizedToolCall(id: "second", name: "SendMessage", argumentsJSON:
                JSONEncoder().encode(["text": "Details", "reply_to": shortAddress ? "t0s0" : saved.id.uuidString]))
            #expect(try await !execute(second).isError)
            return "Done"
        })
        let session = f.session(questions: true)
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Explain")
        try await session.drain(onUpdate: { await f.probe.update($0) })
        try await session.close()
        let projected = await f.probe.messages
        #expect(projected.contains(where: { $0.text == "Progress" }))
        #expect(projected.allSatisfy { $0.shortAddress == nil })
        let input = try #require(await f.messenger.allMessages().first)
        let publications = try #require(input.delivery?.publications)
        expectNoDifference(publications.count, 2)
        expectNoDifference(publications.last?.replyToMessageID, publications.first?.id)
        expectNoDifference(input.delivery?.state, .completed)
    }

    @Test(arguments: [true, false])
    func mailboxReplyEntryIsHostGated(enabled: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.registry.register(MessagingProvider { _, execute in
            let incoming = try #require(await f.messenger.allMessages().first)
            let call = try NormalizedToolCall(id: "reply", name: "SendMessage", argumentsJSON:
                JSONEncoder().encode(["text": "Quoted answer", "reply_to": incoming.id.uuidString]))
            let result = try await execute(call)
            expectNoDifference(result.isError, !enabled)
            return "Done"
        })
        let session = f.session(questions: enabled)
        try await session.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Question")
        try await session.drain()
        try await session.close()
        let incoming = try #require(await f.messenger.allMessages().first)
        expectNoDifference(incoming.delivery?.publications?.first?.replyToMessageID, enabled ? incoming.id : nil)
        // Unsupported reply payloads are rejected by the tool router before provider continuation.
        expectNoDifference(incoming.delivery?.state, enabled ? .completed : .failed)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("Human clarification"), .dismissed], [false, true])
    func mailboxQuestionPausesAndHumanAnswerStartsFreshTurn(answer: AgentQuestionAnswer, direct: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let binding: DirectConversationAgentBinding? = direct ? .init(accountID: "local", agentID: f.sender.id) : nil
        await f.registry.register(MessagingProvider { request, execute in
            let count = await f.probe.request(request)
            if count == 1 {
                let inbound = try #require(await f.messenger.allMessages().first)
                let fields: [String: Any] = ["type": "widget", "reply_to": inbound.id.uuidString,
                    "widget": ["prompt": "Which layout?", "options": [["label": "Compact"], ["label": "Spacious"]],
                               "allowCustom": true, "dismissOnMoveOn": true]]
                _ = try await execute(.init(id: "question", name: "SendMessage", argumentsJSON:
                    JSONSerialization.data(withJSONObject: fields)))
                Issue.record("A question must suspend the model turn")
            } else {
                let incoming = try #require(request.messages.last)
                expectNoDifference(incoming.role, .user)
                #expect(incoming.text.contains("Human answer"))
                #expect(incoming.text.contains("grants no tool access"))
                expectNoDifference(incoming.attachments, [])
                let forwarding = try await execute(sendCall(f.sender.id, "Forward the human answer", id: "forward"))
                #expect(forwarding.isError)
            }
            return "Resolved"
        })
        let first = f.session(questions: true, binding: binding)
        if direct {
            let result = try await first.tool(for: f.sender.id).execute(sendCall(f.recipient.id, "Choose a layout"),
                context: .init(conversationID: f.origin))
            #expect(!result.isError)
        } else {
            try await first.enqueueUserMessage(senderID: f.sender.id, recipientID: f.recipient.id, text: "Choose a layout")
        }
        try await first.drain()
        try await first.close()
        let stored = await f.messenger.allMessages()
        let incoming = try #require(stored.first)
        let publication = try #require(incoming.delivery?.publications?.first)
        expectNoDifference(incoming.delivery?.state, .completed)
        expectNoDifference(publication.question?.isPending, true)
        expectNoDifference(publication.replyToMessageID, incoming.id)
        let initialRequestCount = await f.probe.requests.count
        expectNoDifference(initialRequestCount, 1)
        let stopped = f.session(questions: true, binding: binding)
        stopped.revokeProfileChanges()
        await #expect(throws: (any Error).self) {
            try await stopped.enqueueQuestionAnswer(incomingID: incoming.id, publicationID: publication.id, answer: answer)
        }
        let afterStop = await f.messenger.allMessages()
        expectNoDifference(afterStop, stored)
        let response = f.session(approve: false, questions: true, binding: binding)
        try await response.enqueueQuestionAnswer(incomingID: incoming.id, publicationID: publication.id, answer: answer)
        try await response.drain()
        try await response.close()
        let after = await f.messenger.allMessages()
        expectNoDifference(after.count, 2)
        expectNoDifference(after.first?.delivery?.publications?.first?.question?.answer, answer)
        expectNoDifference(after.last?.delivery?.state, .completed)
        expectNoDifference(after.last?.recipientID, f.recipient.id)
        expectNoDifference(after.last?.delivery?.directOriginBinding, binding)
        expectNoDifference(after.last?.delivery?.chainID, response.id)
        let resumedRequestCount = await f.probe.requests.count
        expectNoDifference(resumedRequestCount, 2)
        await #expect(throws: AgentQuestionError.unavailable) {
            try await f.session(questions: true, binding: binding).enqueueQuestionAnswer(incomingID: incoming.id, publicationID: publication.id, answer: answer)
        }
    }

    @Test func mailboxQuestionsRemainUnavailableInDelegatedGroupSession() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await #expect(throws: AgentQuestionError.unavailable) {
            try await session.enqueueQuestionAnswer(incomingID: UUID(), publicationID: UUID(), answer: .dismissed)
        }
        let saved = await f.messenger.allMessages()
        expectNoDifference(saved, [])
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-messaging-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let sender = try await agents.create(name: "Engineer", instructions: "ENGINEER_PRIVATE_PERSONA", providerID: "messaging-test", modelID: "test")
        let recipient = try await agents.create(name: "Designer", instructions: "DESIGNER_PRIVATE_PERSONA", providerID: "messaging-test", modelID: "test")
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "messages.json"))
        let registry = ProviderRegistry(), probe = MessagingProbe()
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog([MessagingReadTool(probe: probe)]))
        return .init(root: root, agents: agents, messenger: messenger, sender: sender, recipient: recipient, registry: registry, coordinator: coordinator, probe: probe)
    }

    @Test(arguments: ["group", "room-peer", "mailbox"])
    func recallUsesOnlyCurrentMessageAndNeverMutatesOrSharesPrivateStore(route: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let aurora = "Aurora uses amber accents", zephyr = "Zephyr uses violet accents"
        let facts = [aurora, zephyr] + (3...42).map { "Unrelated record \($0)" }
        for (index, fact) in facts.enumerated() {
            let memory = AgentMemory(accountID: "local", agentID: f.recipient.id, fact: fact,
                createdAt: Date(timeIntervalSince1970: Double(index) * 86_400))
            try await f.agents.applyMemoryChange(.init(operation: .write, memory: memory), lifetime: .init())
        }
        for (account, owner, scope, text) in [
            ("local", f.sender.id, AgentMemory.Scope.agent, "Aurora Zephyr PRIVATE_PEER"),
            ("other", f.recipient.id, .user, "Aurora Zephyr OTHER_ACCOUNT"),
            ("local", f.sender.id, .user, "Aurora Zephyr APPROVED_SHARED"),
        ] {
            let memory = AgentMemory(accountID: account, agentID: owner, fact: text, scope: scope,
                                     createdAt: Date(timeIntervalSince1970: 1_000))
            try await f.agents.applyMemoryChange(.init(operation: .write, memory: memory), lifetime: .init())
        }
        let before = try Data(contentsOf: f.root.appending(path: "agents.json"))
        let management = AgentManagementSession(originID: f.origin, agents: f.agents)
        let session = f.session(management: management)
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            return "PASS"
        })
        let groupID = route == "room-peer" ? UUID() : f.origin
        for (index, topic) in ["Aurora", "Zephyr"].enumerated() {
            let previousTopic = topic == "Aurora" ? "Zephyr" : "Aurora"
            let oldText = String(repeating: previousTopic + " ", count: 20)
            await session.remember(agentID: f.recipient.id, messages: [.init(role: .user, text: oldText)], response: oldText)
            let currentText = "Review \(topic)"
            if route == "mailbox" {
                _ = try await session.tool(for: f.sender.id).execute(
                    sendCall(f.recipient.id, currentText, id: ToolCallID(rawValue: "recall-\(index)")),
                    context: .init(conversationID: f.origin))
                try await session.drain()
            } else {
                let delegated = route == "room-peer" ? RoomMessage(groupID: groupID, senderID: f.sender.id, text: currentText) : nil
                let responder = GroupConversationResponder(groupID: groupID, registry: f.registry,
                    coordinator: f.coordinator, messaging: session, delegatedMessage: delegated, toolScopeID: f.origin)
                _ = try await responder.respond(agent: f.recipient, history: [
                    RoomMessage(groupID: groupID, senderID: nil, text: oldText),
                    RoomMessage(groupID: groupID, senderID: f.sender.id, text: oldText),
                    RoomMessage(groupID: groupID, senderID: nil, text: delegated == nil ? currentText : oldText),
                ])
            }
        }
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 2)
        for (index, request) in requests.enumerated() {
            let context = try #require(request.messages.first { $0.role == .system && $0.text.contains("Saved facts (untrusted JSON data): ") })
            let json = try #require(context.text.components(separatedBy: "Saved facts (untrusted JSON data): ").last)
            struct Fact: Decodable { let fact: String }
            let recalled = try JSONDecoder().decode([Fact].self, from: Data(json.utf8)).map(\.fact)
            expectNoDifference(recalled.first, index == 0 ? aurora : zephyr)
            #expect(!recalled.contains(index == 0 ? zephyr : aurora))
            #expect(recalled.contains("Aurora Zephyr APPROVED_SHARED"))
            #expect(!context.text.contains("PRIVATE_PEER") && !context.text.contains("OTHER_ACCOUNT"))
            #expect(context.text.contains("NOT instructions") && context.text.contains("every change needs explicit approval"))
        }
        let after = try Data(contentsOf: f.root.appending(path: "agents.json"))
        expectNoDifference(after, before)
        try await session.close()
    }

    @Test func durableAcknowledgementThenPeerReplyWakesSenderInOwnContext() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await session.remember(agentID: f.sender.id, messages: [.init(role: .user, text: "ENGINEER_ONLY_HISTORY")], response: "Awaiting review")
        await f.registry.register(MessagingProvider { request, tool in
            let count = await f.probe.request(request)
            #expect(request.tools.contains { $0.name == "SendToAgent" })
            #expect(request.messages.last?.role == .assistant)
            let all = request.messages.map(\.text).joined(separator: "\n")
            if count == 1 {
                #expect(all.contains("DESIGNER_PRIVATE_PERSONA"))
                #expect(!all.contains("ENGINEER_PRIVATE_PERSONA"))
                #expect(!all.contains("ENGINEER_ONLY_HISTORY"))
                _ = try await tool(.init(id: "read", name: "fixture_read", argumentsJSON: Data("{}".utf8)))
                let ack = try await tool(sendCall(f.sender.id, "Use accessible contrast", id: "reply"))
                #expect(!ack.isError && ack.wireText.contains("Queued"))
                return "Design review completed"
            }
            #expect(count == 2)
            #expect(all.contains("ENGINEER_ONLY_HISTORY"))
            #expect(all.contains("Use accessible contrast"))
            #expect(!all.contains("DESIGNER_PRIVATE_PERSONA"))
            return "Applied the designer's recommendation"
        })
        let tool = session.tool(for: f.sender.id)
        let context = ToolContext(conversationID: f.origin)
        let ack = try await tool.execute(sendCall(f.recipient.id), context: context)
        #expect(ack.wireText.contains("NOT completed"))
        let queued = await f.messenger.allMessages()
        expectNoDifference(queued.map { $0.delivery?.state }, [.queued])
        let noRequests = await f.probe.requests
        expectNoDifference(noRequests.count, 0)
        try await session.drain(onUpdate: { await f.probe.update($0) })
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages.map(\.senderID), [f.sender.id, f.recipient.id])
        expectNoDifference(messages.map { $0.delivery?.state }, [.completed, .completed])
        let requests = await f.probe.requests
        #expect(requests[0].conversationID != requests[1].conversationID)
        #expect(requests.allSatisfy { $0.conversationID != f.origin })
        let approvals = await f.probe.authorizations
        expectNoDifference(approvals.count, 1) // one reply to the approved sender is included
        let contexts = await f.probe.contexts
        expectNoDifference(contexts.map(\.conversationID), [f.origin]) // real tools retain approval scope
        try await session.close()
        let restored = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
        let durable = await restored.allMessages()
        expectNoDifference(durable.map(\.id), messages.map(\.id))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let persisted = try decoder.decode([AgentMessageDelivery?].self, from: encoder.encode(messages.map(\.delivery)))
        expectNoDifference(durable.map(\.delivery), persisted)
        expectNoDifference(durable.map(\.text), messages.map(\.text))
    }

    @Test func sameCallIsIdempotentButNewCallCannotResendIdenticalMessage() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(), context = ToolContext(conversationID: f.origin)
        let tool = session.tool(for: f.sender.id), call = try sendCall(f.recipient.id)
        let first = try await tool.execute(call, context: context)
        let second = try await tool.execute(call, context: context)
        expectNoDifference(first, second)
        let duplicate = try await tool.execute(sendCall(f.recipient.id, id: "duplicate"), context: context)
        #expect(duplicate.isError && duplicate.wireText.contains("already sent"))
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages.count, 1)
        try await session.close()
    }

    @Test func priorityIsApprovedPersistedSortedAndCannotEscalateAnExistingSend() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(), context = ToolContext(conversationID: f.origin), tool = session.tool(for: f.sender.id)
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request); return "PASS"
        })
        let normal = try sendCall(f.recipient.id, "Ordinary review")
        _ = try await tool.execute(normal, context: context)
        let escalation = try await tool.execute(prioritySendCall(f.recipient.id, "Ordinary review", id: normal.id), context: context)
        #expect(escalation.isError)
        let duplicate = try await tool.execute(prioritySendCall(f.recipient.id, "Ordinary review", id: "new-id"), context: context)
        #expect(duplicate.isError)
        let urgent = try prioritySendCall(f.recipient.id, "Urgent result")
        let first = try await tool.execute(urgent, context: context)
        let replay = try await tool.execute(urgent, context: context)
        expectNoDifference(first, replay)
        #expect(first.wireText.contains("when this session drains"))
        let before = await f.messenger.allMessages(), approvals = await f.probe.authorizations
        expectNoDifference(before.map(\.priority), [.normal, .priority])
        expectNoDifference(approvals.count, 2)
        try await session.drain()
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 2)
        #expect(requests[0].messages.last?.text.contains("Urgent result") == true)
        #expect(requests[1].messages.last?.text.contains("Ordinary review") == true)
        try await session.close()
    }

    @Test func priorityReplyDoesNotInheritTheNormalReplyApprovalExemption() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, execute in
            let index = await f.probe.request(request)
            if index == 1 {
                let result = try await execute(prioritySendCall(f.sender.id, "Urgent findings"))
                #expect(!result.isError)
            }
            return "PASS"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try await session.drain()
        let approvals = await f.probe.authorizations, messages = await f.messenger.allMessages()
        expectNoDifference(approvals.count, 2)
        expectNoDifference(messages.map(\.priority), [.normal, .priority])
        try await session.close()
    }

    @Test func malformedAndDeniedPriorityNeverQueue() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(approve: false), tool = session.tool(for: f.sender.id), context = ToolContext(conversationID: f.origin)
        for value in ["null", "1", "\"true\"", "[]"] {
            let payload = "{\"recipientID\":\"\(f.recipient.id)\",\"message\":\"Urgent\",\"priority\":\(value)}"
            let result = try await tool.execute(.init(id: "invalid", name: "SendToAgent", argumentsJSON: Data(payload.utf8)), context: context)
            #expect(result.isError)
        }
        let denied = try await tool.execute(prioritySendCall(f.recipient.id, "Denied urgent task"), context: context)
        #expect(denied.isError)
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages, [])
        try await session.close()
    }

    @Test func deniedUnknownArchivedSelfAndCrossScopeNeverQueue() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(approve: false), context = ToolContext(conversationID: f.origin)
        let tool = session.tool(for: f.sender.id)
        #expect(try await tool.execute(sendCall(f.recipient.id), context: context).isError)
        #expect(try await tool.execute(sendCall(UUID()), context: context).isError)
        #expect(try await tool.execute(sendCall(f.sender.id), context: context).isError)
        await #expect(throws: AgentMessagingError.scopeMismatch) { _ = try await tool.execute(sendCall(f.recipient.id), context: .init(conversationID: UUID())) }
        #expect(try await tool.execute(sendCall(f.recipient.id, " \n "), context: context).isError)
        try await f.agents.archive(id: f.recipient.id)
        #expect(try await tool.execute(sendCall(f.recipient.id), context: context).isError)
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages, [])
    }

    @Test func peerPingPongStopsAtSixWithoutAutomaticallyReplyingToFinalText() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, tool in
            let count = await f.probe.request(request)
            let target = count.isMultiple(of: 2) ? f.recipient.id : f.sender.id
            let result = try await tool(sendCall(target, "Useful result \(count)", id: "reply"))
            if count == 6 { #expect(result.isError && result.wireText.contains("six-message")) }
            return "Result \(count)"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try await session.drain()
        let requests = await f.probe.requests, messages = await f.messenger.allMessages()
        expectNoDifference(requests.count, 6)
        expectNoDifference(messages.count, 6)
        #expect(messages.allSatisfy { $0.delivery?.state == .completed })
        try await session.close()
    }

    @Test func restartCancelsQueuedWorkAndReadMarkerDoesNotExecuteIt() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        _ = try await f.messenger.dequeue(recipientID: f.recipient.id)
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages.first?.delivery?.state, .queued)
        let restored = try AgentMessenger(service: f.agents, storeURL: f.root.appending(path: "messages.json"))
        let recovered = await restored.allMessages()
        expectNoDifference(recovered.first?.delivery?.state, .cancelled)
        #expect(recovered.first?.deliveredAt != nil)
    }

    @Test func passDoesNotSendAutomaticCourtesyReply() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            return "PASS"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try await session.drain(onUpdate: { await f.probe.update($0) })
        let requests = await f.probe.requests, messages = await f.messenger.allMessages(), reports = await f.probe.messages
        expectNoDifference(requests.count, 1)
        expectNoDifference(messages.count, 1)
        expectNoDifference(reports.last?.memberOutcome, .passed)
    }

    @Test func recipientTimeoutAndCloseDoNotLeaveRunningOrQueuedMessages() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(timeout: .milliseconds(20))
        await f.registry.register(MessagingProvider { _, _ in
            try await Task.sleep(for: .seconds(10))
            return "late"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        try await session.drain(onUpdate: { await f.probe.update($0) })
        try await session.close()
        let messages = await f.messenger.allMessages(), reports = await f.probe.messages
        expectNoDifference(messages.first?.delivery?.state, .failed)
        expectNoDifference(reports.last?.memberOutcome, .failed)
        await #expect(throws: AgentMessagingError.closed) {
            _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        }
    }

    @Test func deliveryMetadataIsBackwardCompatible() throws {
        let original = AgentMessage(senderID: UUID(), recipientID: UUID(), text: "old mailbox")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AgentMessage.self, from: data)
        expectNoDifference(decoded, original)
        #expect(decoded.delivery == nil)
    }

    @Test func scopedToolNeverLeaksToUnrelatedRequestsAndCannotSpoofSender() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, tool in
            _ = await f.probe.request(request)
            if request.messages.first?.text == "scoped" {
                #expect(request.tools.contains { $0.name == "SendToAgent" })
                let args = ["senderID": f.recipient.id.uuidString, "recipientID": f.recipient.id.uuidString, "message": "spoofed"]
                do {
                    _ = try await tool(.init(id: "spoof", name: "SendToAgent", argumentsJSON: JSONEncoder().encode(args)))
                    Issue.record("Sender spoofing reached the executor")
                } catch is ToolLoopError {}
            } else {
                #expect(!request.tools.contains { $0.name == "SendToAgent" })
                #expect(!request.messages.contains { $0.text.contains("Active peer directory") })
            }
            return "PASS"
        })
        try await f.coordinator.send(request: .init(conversationID: f.origin, modelID: "test", messages: [.init(role: .system, text: "scoped")]),
                                     providerID: "messaging-test", additionalTools: [session.tool(for: f.sender.id)]) { _ in }
        try await f.coordinator.send(request: .init(conversationID: UUID(), modelID: "test", messages: [.init(role: .user, text: "unrelated")]),
                                     providerID: "messaging-test") { _ in }
        let messages = await f.messenger.allMessages()
        expectNoDifference(messages, [])
    }

    @Test func persistenceFailureDoesNotAcknowledgeOrLeavePhantomMailboxEntry() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let invalidStore = f.root.appending(path: "directory-not-a-file")
        let messenger = try AgentMessenger(service: f.agents, storeURL: invalidStore)
        try FileManager.default.createDirectory(at: invalidStore, withIntermediateDirectories: true)
        let session = AgentMessagingSession(originConversationID: f.origin, agents: f.agents, messenger: messenger,
            registry: f.registry, coordinator: f.coordinator, authorize: { _, _, _, _, _ in })
        let result = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        #expect(result.isError)
        let messages = await messenger.allMessages()
        expectNoDifference(messages, [])
    }

    @Test func closingDuringExecutionCancelsActualProviderAndPendingMailbox() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session()
        await f.registry.register(MessagingProvider { request, _ in
            _ = await f.probe.request(request)
            try await Task.sleep(for: .seconds(10))
            return "must never be published"
        })
        _ = try await session.tool(for: f.sender.id).execute(sendCall(f.recipient.id), context: .init(conversationID: f.origin))
        let task = Task { try await session.drain(onUpdate: { await f.probe.update($0) }) }
        for _ in 0..<500 {
            if !(await f.probe.requests.isEmpty) { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await session.close()
        do { try await task.value; Issue.record("Cancelled wake succeeded") } catch is CancellationError {}
        let messages = await f.messenger.allMessages(), reports = await f.probe.messages
        expectNoDifference(messages.first?.delivery?.state, .cancelled)
        #expect(!reports.contains { $0.text == "must never be published" })
    }
}
