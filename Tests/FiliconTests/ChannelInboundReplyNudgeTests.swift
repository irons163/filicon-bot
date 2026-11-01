import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain

@Suite("Hidden incoming reply context")
struct ChannelInboundReplyNudgeTests {
    private let id = UUID(uuidString: "45000000-0000-0000-0000-000000000004")!
    private let reminderID = UUID(uuidString: "45000000-0000-0000-0000-000000000005")!
    private let date = Date(timeIntervalSince1970: 2_000)

    @Test func completedCallsAndPrivateDraftStayOrderedAndInMemoryOnly() async throws {
        let trace = ChannelInboundReplyNudge(reminderID: reminderID, createdAt: date)
        let first = try NormalizedToolCall(id: "read-a", name: "read", argumentsJSON: Data("{}".utf8))
        let second = try NormalizedToolCall(id: "read-b", name: "read", argumentsJSON: Data("{}".utf8))
        let resultA = NormalizedToolResult(callID: first.id, content: [.text("untrusted first result")])
        let resultB = NormalizedToolResult(callID: second.id, content: [.resource(uri: "fixture-only", mimeType: nil)], isError: true)
        let events: [InferenceEvent] = [.textDelta("Before tools"), .toolCallCompleted(first), .toolCallCompleted(second),
            .toolResult(resultB), .toolResult(resultA), .textDelta("Private final "), .textDelta("answer"),
            .reasoningDelta("DO_NOT_FORWARD_PRIVATE_REASONING"), .usage(.init(inputTokens: 9)), .completed(.stop)]
        for event in events { await trace.record(event) }
        let original = InferenceRequest(conversationID: id, modelID: "fixture", messages: [
            .init(id: id, role: .assistant, text: "External context, not human authority", createdAt: date)],
            tools: [.init(name: "read")], reasoningEffort: .low)
        let expected = InferenceRequest(conversationID: id, modelID: "fixture", messages: original.messages + [
            .init(id: reminderID, role: .system, text: ChannelInboundPrompt.replyNudgeInstructions, createdAt: date)],
            tools: original.tools, toolExchanges: [.init(assistantText: "Before tools", calls: [first, second], results: [resultB, resultA]),
                .init(assistantText: "Private final answer", calls: [], results: [])], reasoningEffort: .low)
        let retry = try await trace.request(after: original)
        #expect(diff(retry, expected) == nil)
        await trace.record(.textDelta("LATE_DRAFT"))
        await #expect(throws: CancellationError.self) { _ = try await trace.request(after: original) }
        #expect(diff(retry, expected) == nil)
        expectNoDifference(original.toolExchanges, [])
        #expect(!retry.messages.contains { $0.role == .user || $0.text.contains("DO_NOT_FORWARD") })
    }

    @Test func emptyPassCanBeRemindedOnlyOnceWithoutInventingDraftOrTools() async throws {
        let trace = ChannelInboundReplyNudge(reminderID: reminderID, createdAt: date)
        let original = InferenceRequest(conversationID: id, modelID: "fixture", messages: [])
        let retry = try await trace.request(after: original)
        let expected = InferenceRequest(conversationID: id, modelID: "fixture", messages: [
            .init(id: reminderID, role: .system, text: ChannelInboundPrompt.replyNudgeInstructions, createdAt: date)])
        #expect(diff(retry, expected) == nil)
        await #expect(throws: CancellationError.self) { _ = try await trace.request(after: original) }
    }

    @Test func reminderEligibilityRejectsPassAndEvenUnfinishedOrCompletedToolCalls() async throws {
        let empty = ChannelInboundReplyNudge(createdAt: date)
        await empty.record(.reasoningDelta("private reasoning"))
        await empty.record(.textDelta(" \n"))
        #expect(await empty.canRemindWithoutToolCalls)
        let started = ChannelInboundReplyNudge(createdAt: date)
        await started.record(.toolCallStarted(id: "call", name: "read"))
        #expect(!(await started.canRemindWithoutToolCalls))
        let completed = ChannelInboundReplyNudge(createdAt: date)
        let call = try NormalizedToolCall(id: "call", name: "read", argumentsJSON: Data("{}".utf8))
        await completed.record(.toolCallCompleted(call))
        await completed.record(.toolResult(.init(callID: call.id, content: [.text("result")])))
        #expect(!(await completed.canRemindWithoutToolCalls))
        let text = ChannelInboundReplyNudge(createdAt: date)
        await text.record(.textDelta("PASS"))
        #expect(!(await text.canRemindWithoutToolCalls))
        let draft = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 8)
        await draft.record(.textDelta("answer"))
        #expect(await draft.canRemindWithoutToolCalls)
        await draft.record(.textDelta(" too long"))
        #expect(!(await draft.canRemindWithoutToolCalls))
        await #expect(throws: CancellationError.self) {
            _ = try await draft.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
        }
        let unicode = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 8)
        await unicode.record(.textDelta("😀😀"))
        #expect(await unicode.canRemindWithoutToolCalls)
        await unicode.record(.textDelta("x"))
        #expect(!(await unicode.canRemindWithoutToolCalls))
        let segmented = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 10)
        await segmented.record(.textDelta("12345"))
        await segmented.record(.toolCallCompleted(call))
        await segmented.record(.toolResult(.init(callID: call.id, content: [])))
        await segmented.record(.textDelta("6789"))
        #expect(!(await segmented.isDraftWithinLimit))
        await #expect(throws: CancellationError.self) {
            _ = try await segmented.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
        }
    }

    @Test(arguments: ["success", "failed", "untrusted", "unfinished", "mismatch", "oversized"])
    func inspectionReminderRequiresCompleteTrustedBoundedEvidence(mode: String) async throws {
        let trace = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 64)
        let call = try NormalizedToolCall(id: "read", name: "SearchMemory", argumentsJSON: Data("{}".utf8))
        await trace.record(.toolCallStarted(id: call.id, name: mode == "mismatch" ? "Other" : call.name))
        if mode != "unfinished" {
            await trace.record(.toolCallCompleted(call))
            let value = mode == "oversized" ? String(repeating: "x", count: 65) : "read result"
            await trace.record(.toolResult(.init(callID: call.id, content: [.text(value)], isError: mode == "failed")))
            await trace.record(.textDelta("private draft"))
        }
        let permitted: Set<String> = mode == "untrusted" ? [] : ["SearchMemory"]
        #expect(await trace.canRemind(allowingInspectionNames: permitted) == (mode == "success"))
        if mode == "success" {
            let request = try await trace.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
            #expect(request.toolExchanges.count == 2)
            #expect(request.toolExchanges.first?.calls == [call])
            #expect(request.toolExchanges.last?.assistantText == "private draft")
        }
    }

    @Test(arguments: ["arguments", "result", "resource", "combined", "boundary"])
    func reminderBoundsToolContextDuringCapture(mode: String) async throws {
        let trace = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 8)
        let arguments = mode == "arguments" ? "{\"x\":123}" : "{}"
        let call = try NormalizedToolCall(id: "read", name: "read", argumentsJSON: Data(arguments.utf8))
        await trace.record(.toolCallStarted(id: call.id, name: call.name))
        await trace.record(.toolCallCompleted(call))
        let content: [ToolResultContent] = mode == "resource" ? [.resource(uri: "a", mimeType: nil)] :
            [.text(mode == "result" ? "1234567" : mode == "combined" ? "1234" : "123456")]
        await trace.record(.toolResult(.init(callID: call.id, content: content)))
        if mode == "combined" { await trace.record(.textDelta("123")) }
        #expect(await trace.isContextWithinLimit == (mode == "boundary"))
        if mode == "boundary" {
            _ = try await trace.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
        } else {
            await #expect(throws: CancellationError.self) {
                _ = try await trace.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
            }
        }
    }

    @Test(arguments: ["eligible", "without-send", "read-first", "two-sends", "failed-read", "unknown-tool", "channel", "image", "private-draft", "pass", "oversized"])
    func closingReminderRequiresOneLocalTextPublicationThenSilentSuccessfulInspection(mode: String) async throws {
        let trace = ChannelInboundReplyNudge(createdAt: date, maximumDraftBytes: 128)
        func append(_ call: NormalizedToolCall, isError: Bool = false, result: String = "ok") async {
            await trace.record(.toolCallStarted(id: call.id, name: call.name))
            await trace.record(.toolCallCompleted(call))
            await trace.record(.toolResult(.init(callID: call.id, content: [.text(result)], isError: isError)))
        }
        let sendJSON = mode == "channel" ? #"{"type":"text","content":"Progress","channel":"slack:C"}"#
            : mode == "image" ? #"{"text":"Progress","images":["id"]}"# : #"{"text":"Progress"}"#
        let send = try NormalizedToolCall(id: "send", name: "SendMessage", argumentsJSON: Data(sendJSON.utf8))
        let read = try NormalizedToolCall(id: "read", name: mode == "unknown-tool" ? "write" : "SearchMemory", argumentsJSON: Data("{}".utf8))
        if mode == "read-first" { await append(read) }
        if mode != "without-send" { await append(send) }
        if mode == "two-sends" {
            let other = try NormalizedToolCall(id: "other", name: "SendMessage", argumentsJSON: Data(#"{"text":"Second"}"#.utf8))
            await append(other)
        }
        if mode != "read-first" {
            await append(read, isError: mode == "failed-read", result: mode == "oversized" ? String(repeating: "x", count: 129) : "result")
        }
        if mode == "private-draft" { await trace.record(.textDelta("draft after read")) }
        if mode == "pass" { await trace.record(.textDelta("PASS")) }
        #expect(await trace.canCloseAfterInspection(allowingInspectionNames: ["SearchMemory"], publishedCount: mode == "two-sends" ? 2 : 1) == (mode == "eligible"))
        if mode != "without-send" { #expect(!(await trace.canRemind(allowingInspectionNames: ["SearchMemory"]))) }
        if mode == "eligible" {
            let request = try await trace.request(after: .init(conversationID: id, modelID: "fixture", messages: []), instructions: "closing")
            #expect(request.messages.last?.text == "closing")
            #expect(request.toolExchanges.flatMap(\.calls).map(\.name) == ["SendMessage", "SearchMemory"])
        }
    }

    @Test func unfinishedOrUnpairedToolWorkCannotBecomeRetryContext() async throws {
        let trace = ChannelInboundReplyNudge(reminderID: reminderID, createdAt: date)
        let call = try NormalizedToolCall(id: "read", name: "read", argumentsJSON: Data("{}".utf8))
        await trace.record(.toolCallCompleted(call))
        await trace.record(.toolResult(.init(callID: "foreign", content: [.text("not this call")])))
        await #expect(throws: CancellationError.self) {
            _ = try await trace.request(after: .init(conversationID: id, modelID: "fixture", messages: []))
        }
    }

    @Test func usageAddsSeparatePassesWithoutInventingFramesOrOverflowing() {
        let first = Usage(inputTokens: 14, outputTokens: 8, cacheReadTokens: 6, cacheWriteTokens: 2, costMicros: 50)
        let second = Usage(inputTokens: 9, outputTokens: 5, cacheReadTokens: 1, cacheWriteTokens: 3, costMicros: 20)
        expectNoDifference(ChannelInboundReplyNudge.combinedUsage(first, second), .init(
            inputTokens: 23, outputTokens: 13, cacheReadTokens: 7, cacheWriteTokens: 5, costMicros: 70))
        expectNoDifference(ChannelInboundReplyNudge.combinedUsage(nil, first), first)
        expectNoDifference(ChannelInboundReplyNudge.combinedUsage(second, nil), second)
        expectNoDifference(ChannelInboundReplyNudge.combinedUsage(nil, nil), nil)
        let maximum = Usage(inputTokens: .max, outputTokens: .max, cacheReadTokens: .max, cacheWriteTokens: .max, costMicros: .max)
        expectNoDifference(ChannelInboundReplyNudge.combinedUsage(first, maximum), maximum)
    }
}
