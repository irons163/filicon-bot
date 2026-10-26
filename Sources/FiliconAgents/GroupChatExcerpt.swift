import Foundation
import FiliconDomain

/// A user-selected text copy. It carries no source chat identity, attachments,
/// reasoning, tool records, credentials, memory or permission handles.
public struct GroupChatExcerpt: Codable, Hashable, Sendable {
    public let sourceTitle: String
    public let role: MessageRole
    public let text: String

    public init(sourceTitle: String, role: MessageRole, text: String) throws {
        guard [.user, .assistant].contains(role), sourceTitle.utf8.count <= 1_024,
              text.count <= 4_000, text.utf8.count <= 16_000,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sourceTitle.contains("\0"), !text.contains("\0") else { throw AgentPublicationError.invalid }
        self.sourceTitle = sourceTitle; self.role = role; self.text = text
    }

    private enum CodingKeys: String, CodingKey { case sourceTitle, role, text }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(sourceTitle: values.decode(String.self, forKey: .sourceTitle),
                role: values.decode(MessageRole.self, forKey: .role), text: values.decode(String.self, forKey: .text))
        } catch {
            throw DecodingError.dataCorruptedError(forKey: .text, in: values, debugDescription: "Invalid shared chat excerpt")
        }
    }
}

public typealias GroupMessageCommitGuard = @Sendable (_ operation: () throws -> Void) throws -> Void

/// Bounded text history reviewed for a new discussion. Original message IDs,
/// replies, reactions, tools and media are deliberately not execution inputs.
public struct GroupForkContext: Codable, Hashable, Sendable {
    public let sourceGroupName: String
    public let entries: [GroupChatExcerpt]
    public let omittedMessageCount: Int

    public init(sourceGroupName: String, entries: [GroupChatExcerpt], omittedMessageCount: Int) throws {
        guard sourceGroupName.utf8.count <= 1_024, !sourceGroupName.contains("\0"),
              !entries.isEmpty, entries.count <= 40, (0...1_000_000).contains(omittedMessageCount),
              try JSONEncoder().encode(entries).count <= 64_000 else { throw AgentPublicationError.invalid }
        self.sourceGroupName = sourceGroupName; self.entries = entries; self.omittedMessageCount = omittedMessageCount
    }
    private enum CodingKeys: String, CodingKey { case sourceGroupName, entries, omittedMessageCount }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(sourceGroupName: values.decode(String.self, forKey: .sourceGroupName),
            entries: values.decode([GroupChatExcerpt].self, forKey: .entries),
            omittedMessageCount: values.decode(Int.self, forKey: .omittedMessageCount))
    }
    public static func canCopy(_ message: RoomMessage) -> Bool {
        message.memberOutcome == nil && message.toolActivities.isEmpty && message.question == nil
            && message.secretRequest == nil && message.cursorAgent == nil && message.routineWake == nil
            && message.externalPublication == nil && message.sharedExcerpt == nil
            && (try? GroupChatExcerpt(sourceTitle: "", role: message.senderID == nil ? .user : .assistant, text: message.text)) != nil
    }
}
