import Foundation

/// Exact, bounded host actions. The reviewed value and the value executed by
/// the host must be the same parsed object; no prior output is interpolated.
public enum AgentWorkflowActionPayload: Hashable, Sendable {
    case notification(title: String, body: String)
    case draft(conversationID: UUID, text: String)
    case transcriptNote(conversationID: UUID, text: String)

    public static func parse(action: AgentWorkflowAllowedAction, json: String) throws -> Self {
        guard json.utf8.count <= AgentWorkflowLimits.maximumActionPayloadBytes else {
            throw AgentWorkflowActionPayloadError.invalid
        }
        var parser = FlatActionJSONObject(bytes: Array(json.utf8))
        let fields = try parser.parse()
        switch action {
        case .notify:
            guard Set(fields.keys) == ["title", "body"],
                  let title = fields["title"], let body = fields["body"],
                  validText(title, maximumBytes: 256), validText(body, maximumBytes: 4_096) else {
                throw AgentWorkflowActionPayloadError.invalid
            }
            return .notification(title: title, body: body)
        case .createDraft, .appendTranscriptNote:
            guard Set(fields.keys) == ["conversation_id", "text"],
                  let rawID = fields["conversation_id"], let id = UUID(uuidString: rawID),
                  let text = fields["text"], validText(text, maximumBytes: 16_384) else {
                throw AgentWorkflowActionPayloadError.invalid
            }
            return action == .createDraft ? .draft(conversationID: id, text: text) : .transcriptNote(conversationID: id, text: text)
        }
    }

    private static func validText(_ text: String, maximumBytes: Int) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maximumBytes else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n" || scalar == "\r" || scalar == "\t"
        }
    }
}

public enum AgentWorkflowActionPayloadError: LocalizedError, Equatable, Sendable {
    case invalid
    public var errorDescription: String? { "The workflow action payload is invalid." }
}

/// A host can present this immutable value for approval and later use the
/// same value for execution. Constructing it grants no authority by itself.
public struct AgentWorkflowActionReviewPlan: Hashable, Sendable {
    public let accountID: String
    public let request: AgentWorkflowActionRequest
    public let payload: AgentWorkflowActionPayload

    public init(accountID: String, request: AgentWorkflowActionRequest) throws {
        try Task.checkCancellation()
        guard !accountID.isEmpty, accountID.utf8.count <= 256,
              accountID == accountID.trimmingCharacters(in: .whitespacesAndNewlines),
              !accountID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let workflow = request.workflow, let agentID = request.agentID,
              workflow.id == request.workflowID, workflow.agentID == agentID,
              request.generation > 0, workflow.steps.indices.contains(request.stepIndex),
              case .action(let name, let text) = workflow.steps[request.stepIndex],
              name == request.action.rawValue, text == request.payload,
              let executionLease = request.executionLease else {
            throw AgentWorkflowActionPayloadError.invalid
        }
        try executionLease.check()
        self.accountID = accountID
        self.request = request
        self.payload = try AgentWorkflowActionPayload.parse(action: request.action, json: request.payload)
        try executionLease.check()
    }

    public func checkExecutionLease() throws {
        guard let executionLease = request.executionLease else { throw CancellationError() }
        try executionLease.check()
    }

    /// Hold both lifecycle and durable-definition fences through the final
    /// synchronous effect. The operation must not reenter either fence.
    public func commitFenced<Value>(_ operation: () throws -> Value) throws -> Value {
        guard let executionLease = request.executionLease, let definitionLease = request.definitionLease else {
            throw AgentWorkflowActionPayloadError.invalid
        }
        return try executionLease.commit { try definitionLease.commit(operation) }
    }
}

/// Only a flat JSON object of string keys and string values is accepted.
/// Parsing each string with JSONDecoder preserves JSON escaping while allowing
/// duplicate keys (including differently escaped spellings) to be rejected.
private struct FlatActionJSONObject {
    let bytes: [UInt8]
    private var index = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func parse() throws -> [String: String] {
        whitespace()
        try consume(0x7B) // {
        whitespace()
        var result: [String: String] = [:]
        if next == 0x7D { index += 1; whitespace(); guard index == bytes.count else { throw AgentWorkflowActionPayloadError.invalid }; return result }
        while true {
            let key = try string()
            guard result[key] == nil else { throw AgentWorkflowActionPayloadError.invalid }
            whitespace(); try consume(0x3A); whitespace() // :
            result[key] = try string()
            whitespace()
            if next == 0x7D { index += 1; break }
            try consume(0x2C); whitespace() // ,
        }
        whitespace()
        guard index == bytes.count else { throw AgentWorkflowActionPayloadError.invalid }
        return result
    }

    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }
    private mutating func whitespace() {
        while let value = next, [0x20, 0x09, 0x0A, 0x0D].contains(value) { index += 1 }
    }
    private mutating func consume(_ value: UInt8) throws {
        guard next == value else { throw AgentWorkflowActionPayloadError.invalid }
        index += 1
    }
    private mutating func string() throws -> String {
        let start = index
        try consume(0x22)
        while let value = next {
            if value == 0x22 {
                index += 1
                do { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<index])) }
                catch { throw AgentWorkflowActionPayloadError.invalid }
            }
            guard value >= 0x20 else { throw AgentWorkflowActionPayloadError.invalid }
            if value == 0x5C {
                index += 1
                guard next != nil else { throw AgentWorkflowActionPayloadError.invalid }
            }
            index += 1
        }
        throw AgentWorkflowActionPayloadError.invalid
    }
}
