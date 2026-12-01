import Foundation

/// A locally reviewed, data-only transcript note. Its content is stored in an
/// inert card rather than as model instructions or a message to another person.
public struct WorkflowTranscriptNotePublication: Hashable, Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let binding: DirectConversationAgentBinding
    public let text: String
    public let createdAt: Date

    public init(id: UUID, conversationID: UUID, binding: DirectConversationAgentBinding, text: String, createdAt: Date) {
        self.id = id; self.conversationID = conversationID; self.binding = binding
        self.text = text; self.createdAt = createdAt
    }

    public var isValid: Bool {
        !binding.accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= 16_384 && createdAt.timeIntervalSince1970.isFinite
            && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\r" && $0 != "\t" })
    }

    public var message: ChatMessage {
        let card = TranscriptCard(id: id, lifecycle: .succeeded, createdAt: createdAt, updatedAt: createdAt,
                                  payload: .notice(.init(title: "Workflow note", message: text)))
        return ChatMessage(id: id, role: .system, text: "", createdAt: createdAt, transcriptCards: [card])
    }
}
