import CryptoKit
import Foundation
import FiliconAgents
import FiliconDomain
import FiliconPersistence

/// An explicit human preference, not an execution or tool permission. Every
/// read still needs the current host account, binding, persona and membership.
public struct GroupContextLink: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let accountID: String
    public let conversationID: UUID
    public let agentID: UUID
    public let groupID: UUID
    public let memberIDs: [UUID]
    public let identityDigest: String

    public init(id: UUID = UUID(), accountID: String, conversationID: UUID, agentID: UUID,
                groupID: UUID, memberIDs: [UUID], identityDigest: String) throws {
        guard !accountID.isEmpty, accountID.utf8.count <= 512,
              !accountID.contains("\0"), !memberIDs.isEmpty, memberIDs.count <= 50,
              Set(memberIDs).count == memberIDs.count, memberIDs.contains(agentID),
              identityDigest.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
            throw GroupContextLinkError.invalid
        }
        self.id = id; self.accountID = accountID; self.conversationID = conversationID; self.agentID = agentID
        self.groupID = groupID; self.memberIDs = memberIDs; self.identityDigest = identityDigest
    }
    public static func digest(profile: AgentProfile, reasoning: ReasoningEffort) throws -> String {
        let data = try JSONEncoder().encode([profile.id.uuidString, profile.name, profile.title, profile.summary,
            profile.instructions, profile.providerID.rawValue, profile.modelID.rawValue, reasoning.rawValue])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    fileprivate func validate() throws {
        _ = try Self(id: id, accountID: accountID, conversationID: conversationID, agentID: agentID,
                     groupID: groupID, memberIDs: memberIDs, identityDigest: identityDigest)
    }
}

public enum GroupContextLinkError: String, LocalizedError, Sendable {
    case invalid = "This group context link is invalid or no longer available. Review the group and agent again."
    case unavailable = "Group context links are unavailable. No group context was shared."
    case full = "The group context link limit has been reached. Remove an existing link first."
    public var errorDescription: String? { rawValue }
}

/// Small, bounded preference file. Saves are synchronous so the host can hold
/// its original consent/binding/membership fence through the atomic write.
public final class GroupContextLinkStore: @unchecked Sendable {
    private struct State: Codable { let schemaVersion: Int; var links: [GroupContextLink] }
    private let url: URL
    private let lock = NSLock()
    private var state: State
    public init(url: URL) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            let bytes = try Data(contentsOf: url)
            guard bytes.count <= 262_144 else { throw GroupContextLinkError.invalid }
            state = try JSONDecoder().decode(State.self, from: bytes)
        } else { state = .init(schemaVersion: 1, links: []) }
        guard state.schemaVersion == 1, state.links.count <= 50,
              Set(state.links.map(\.conversationID)).count == state.links.count,
              Set(state.links.map(\.id)).count == state.links.count else { throw GroupContextLinkError.invalid }
        try state.links.forEach { try $0.validate() }
    }
    public func links() -> [GroupContextLink] { lock.withLock { state.links } }
    public func save(_ link: GroupContextLink, commit: ConversationCommitGuard) throws {
        try link.validate()
        try lock.withLock {
            var next = state
            next.links.removeAll { $0.conversationID == link.conversationID }
            guard next.links.count < 50, !next.links.contains(where: { $0.id == link.id }) else { throw GroupContextLinkError.full }
            next.links.append(link)
            try commit { try write(next) }
        }
    }
    public func remove(_ link: GroupContextLink) throws {
        try lock.withLock {
            guard state.links.contains(link) else { return }
            var next = state; next.links.removeAll { $0 == link }
            try write(next)
        }
    }
    private func write(_ next: State) throws {
        let data = try JSONEncoder().encode(next)
        guard data.count <= 262_144 else { throw GroupContextLinkError.full }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        state = next
    }
}
