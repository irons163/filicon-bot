import Foundation
import FiliconDomain

/// In-memory inference context only. Neither private drafts nor the host
/// reminder become saved messages, reference targets or publication grants.
public actor ChannelInboundReplyNudge {
    private let reminderID: UUID
    private let createdAt: Date
    private let instructions: String
    private let maximumDraftBytes: Int?
    private var text = ""
    private var calls: [NormalizedToolCall] = []
    private var results: [NormalizedToolResult] = []
    private var exchanges: [ToolExchange] = []
    private var used = false
    private var observedToolCall = false
    private var startedCalls: [ToolCallID: ToolName] = [:]
    private var invalidCallTrace = false
    private var draftExceededLimit = false
    private var draftBytes = 0
    private(set) public var publicationDenied = false
    /// Includes the captured draft and tool payloads when a limit is configured.
    public var isDraftWithinLimit: Bool { !draftExceededLimit }
    public var isContextWithinLimit: Bool { !draftExceededLimit }
    public var canRemindWithoutToolCalls: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return !observedToolCall && !draftExceededLimit && !["PASS", "(PASS)"].contains(trimmed)
    }

    /// Only complete, successful calls to actual host-marked inspection tools
    /// may be supplied as context. This never grants the reminder those tools.
    public func canRemind(allowingInspectionNames names: Set<String>) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !["PASS", "(PASS)"].contains(trimmed) else { return false }
        return validEvidence(allowingInspectionNames: names, allowTextPublication: false)
    }

    /// A single saved text update followed by a successful inspection may need
    /// a result. Never treat an image, channel send, question or other effect as
    /// an acknowledgement, and never replay any tool in the closing pass.
    public func canCloseAfterInspection(allowingInspectionNames names: Set<String>, publishedCount: Int) -> Bool {
        guard publishedCount == 1, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let last = exchanges.last, !last.calls.isEmpty,
              last.calls.allSatisfy({ names.contains($0.name.rawValue) }),
              exchanges.flatMap(\.calls).filter({ $0.name == "SendMessage" }).count == 1 else { return false }
        return validEvidence(allowingInspectionNames: names, allowTextPublication: true)
    }

    private func validEvidence(allowingInspectionNames names: Set<String>, allowTextPublication: Bool) -> Bool {
        guard !draftExceededLimit, !invalidCallTrace, calls.isEmpty, results.isEmpty else { return false }
        var remaining = maximumDraftBytes ?? 32_000
        func take(_ bytes: Int) -> Bool {
            guard bytes >= 0, remaining >= bytes else { return false }
            remaining -= bytes
            return true
        }
        guard take(text.utf8.count) else { return false }
        var completed: Set<ToolCallID> = []
        for exchange in exchanges {
            guard take(exchange.assistantText.utf8.count), exchange.calls.count == exchange.results.count,
                  Set(exchange.calls.map(\.id)) == Set(exchange.results.map(\.callID)),
                  exchange.results.allSatisfy({ !$0.isError }) else { return false }
            for call in exchange.calls {
                let allowed = names.contains(call.name.rawValue) || (allowTextPublication && Self.isLocalTextPublication(call))
                guard allowed, startedCalls[call.id] == call.name,
                      completed.insert(call.id).inserted, take(call.argumentsJSON.count) else { return false }
            }
            for result in exchange.results {
                for content in result.content {
                    switch content {
                    case .text(let value): guard take(value.utf8.count) else { return false }
                    case .resource(let uri, let mime):
                        guard take(uri.utf8.count), take(mime?.utf8.count ?? 0), take(16) else { return false }
                    }
                }
            }
        }
        return completed == Set(startedCalls.keys) && (observedToolCall == !completed.isEmpty)
    }

    private static func isLocalTextPublication(_ call: NormalizedToolCall) -> Bool {
        guard call.name == "SendMessage",
              let value = (try? JSONSerialization.jsonObject(with: call.argumentsJSON)) as? [String: Any],
              Set(value.keys).isSubset(of: ["text", "type", "content", "reply_to"]) else { return false }
        if let type = value["type"] as? String {
            return type == "text" && value["text"] == nil && (value["content"] as? String)?.isEmpty == false
        }
        return value["content"] == nil && (value["text"] as? String)?.isEmpty == false
    }

    public init(reminderID: UUID = UUID(), createdAt: Date, instructions: String = ChannelInboundPrompt.replyNudgeInstructions,
                maximumDraftBytes: Int? = nil) {
        self.reminderID = reminderID; self.createdAt = createdAt; self.instructions = instructions
        self.maximumDraftBytes = maximumDraftBytes
    }

    public func record(_ event: InferenceEvent) {
        guard !used, !draftExceededLimit else { return }
        switch event {
        case .textDelta(let delta):
            guard capture(delta.utf8.count) else { return }
            text += delta
        case .toolCallStarted(let id, let name):
            observedToolCall = true
            if startedCalls.updateValue(name, forKey: id) != nil { invalidCallTrace = true }
        case .toolCallCompleted(let call):
            observedToolCall = true
            guard capture(call.argumentsJSON.count) else { return }
            calls.append(call)
        case .toolResult(let result):
            for content in result.content {
                switch content {
                case .text(let value):
                    guard capture(value.utf8.count) else { return }
                case .resource(let uri, let mime):
                    guard capture(uri.utf8.count), capture(mime?.utf8.count ?? 0), capture(16) else { return }
                }
            }
            results.append(result)
            if !calls.isEmpty, results.count == calls.count, Set(results.map(\.callID)) == Set(calls.map(\.id)) {
                exchanges.append(.init(assistantText: text, calls: calls, results: results))
                text = ""; calls = []; results = []
            }
        default: break
        }
    }

    /// Discard already captured context on overflow so it cannot be forwarded.
    private func capture(_ bytes: Int) -> Bool {
        guard let limit = maximumDraftBytes else { return true }
        guard limit >= 0, bytes >= 0, draftBytes <= limit, bytes <= limit - draftBytes else {
            draftExceededLimit = true
            text = ""; calls = []; results = []; exchanges = []; startedCalls = [:]; draftBytes = 0
            return false
        }
        draftBytes += bytes
        return true
    }

    /// Explicit human refusal is distinct from a malformed or failed tool call.
    public func recordPublicationDenial() { publicationDenied = true }

    /// The caller must first prove successful completion, no publication, and
    /// the still-live original native scope. This object conveys no authority.
    public func request(after original: InferenceRequest, instructions override: String? = nil) throws -> InferenceRequest {
        guard !used, !draftExceededLimit, calls.isEmpty, results.isEmpty else { throw CancellationError() }
        used = true
        let tail: [ToolExchange] = text.isEmpty ? [] : [.init(assistantText: text, calls: [], results: [])]
        return .init(conversationID: original.conversationID, modelID: original.modelID,
            messages: original.messages + [.init(id: reminderID, role: .system,
                text: override ?? instructions, createdAt: createdAt)],
            tools: original.tools, toolExchanges: original.toolExchanges + exchanges + tail,
            attachmentsByMessageID: original.attachmentsByMessageID, reasoningEffort: original.reasoningEffort)
    }

    /// Each provider pass has its own cumulative usage frames. Max-merge is
    /// correct inside a pass, not across two separately billed passes.
    public nonisolated static func combinedUsage(_ first: Usage?, _ second: Usage?) -> Usage? {
        guard let first else { return second }
        guard let second else { return first }
        func sum<Value: FixedWidthInteger>(_ lhs: Value, _ rhs: Value) -> Value {
            let result = lhs.addingReportingOverflow(rhs)
            return result.overflow ? .max : result.partialValue
        }
        return .init(inputTokens: sum(first.inputTokens, second.inputTokens),
            outputTokens: sum(first.outputTokens, second.outputTokens),
            cacheReadTokens: sum(first.cacheReadTokens, second.cacheReadTokens),
            cacheWriteTokens: sum(first.cacheWriteTokens, second.cacheWriteTokens),
            costMicros: sum(first.costMicros, second.costMicros))
    }
}
