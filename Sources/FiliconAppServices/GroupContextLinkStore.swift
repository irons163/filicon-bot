import CryptoKit
import Darwin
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

/// An exact local authority change, scoped to links that depend on it.
public enum GroupContextLinkRevocationScope: Sendable {
    case agent(UUID), group(UUID), conversation(UUID)

    public func contains(_ link: GroupContextLink) -> Bool {
        switch self {
        case .agent(let id): link.agentID == id
        case .group(let id): link.groupID == id
        case .conversation(let id): link.conversationID == id
        }
    }
}

/// Holds the nonblocking cross-process fence until the authority write ends.
public final class GroupContextAuthorityMutation: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    fileprivate init(descriptor: Int32) { self.descriptor = descriptor }
    public func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
    deinit { close() }
}

/// Small, bounded preference file. Saves are synchronous so the host can hold
/// its original consent/binding/membership fence through the atomic write.
public final class GroupContextLinkStore: @unchecked Sendable {
    private struct State: Codable {
        let schemaVersion: Int
        var links: [GroupContextLink]
        // Nil is the legacy initial revision. Authority changes replace it
        // even when no link exists, invalidating already-open reviews.
        var reviewRevision: UUID? = nil
    }
    private struct DurableAgents: Decodable {
        let agents: [AgentProfile]?
        let sidebarVisibility: [AgentSidebarVisibility]?
    }
    private struct DurableGroups: Decodable { let groups: [AgentGroup]? }
    private let url: URL
    private let lock = NSLock()
    private var state: State
    public init(url: URL) throws {
        self.url = url
        state = try Self.read(url)
    }
    private static func read(_ url: URL) throws -> State {
        let state: State
        if FileManager.default.fileExists(atPath: url.path) {
            let bytes = try Data(contentsOf: url)
            guard bytes.count <= 262_144 else { throw GroupContextLinkError.invalid }
            state = try JSONDecoder().decode(State.self, from: bytes)
        } else { state = .init(schemaVersion: 1, links: []) }
        guard state.schemaVersion == 1, state.links.count <= 50,
              Set(state.links.map(\.conversationID)).count == state.links.count,
              Set(state.links.map(\.id)).count == state.links.count else { throw GroupContextLinkError.invalid }
        try state.links.forEach { try $0.validate() }
        return state
    }
    public func links() -> [GroupContextLink] { lock.withLock { state.links } }
    /// Re-read the durable preference before using a cached grant. Atomic
    /// replacement yields either the old or new complete snapshot.
    public func currentlyContains(_ link: GroupContextLink) throws -> Bool {
        try lock.withLock { try Self.read(url).links.contains(link) }
    }
    public func currentReviewRevision() throws -> UUID? {
        try lock.withLock { try withFileLock { try Self.read(url).reviewRevision } }
    }
    /// Read the durable identity and audience without creating service actors,
    /// which can perform startup recovery writes. This is a point-in-time check;
    /// unrelated history, memories and tool records are not decoded.
    public func currentlyMatchesAuthority(_ link: GroupContextLink, reasoning: ReasoningEffort) throws -> Bool {
        let root = url.deletingLastPathComponent()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let agents = try decoder.decode(DurableAgents.self, from: Data(contentsOf: root.appending(path: "agents.json")))
        let groups = try decoder.decode(DurableGroups.self, from: Data(contentsOf: root.appending(path: "groups.json")))
        let profiles = (agents.agents ?? []).filter { $0.id == link.agentID }
        let matches = (groups.groups ?? []).filter { $0.id == link.groupID }
        let visibility = (agents.sidebarVisibility ?? []).filter {
            $0.accountID == link.accountID && $0.agentID == link.agentID && $0.conversationID == link.conversationID
        }
        guard profiles.count == 1, let profile = profiles.first, profile.archivedAt == nil,
              matches.count == 1, matches.first?.memberIDs == link.memberIDs,
              visibility.count <= 1, visibility.first?.hidden != true else { return false }
        return try GroupContextLink.digest(profile: profile, reasoning: reasoning) == link.identityDigest
    }
    public func save(_ link: GroupContextLink, commit: ConversationCommitGuard) throws {
        try save(link, expectedRevision: nil, checksRevision: false, commit: commit)
    }
    /// A review cannot create new consent after any participating host has
    /// changed authority since it was prepared, including change-and-restore.
    public func saveReviewed(_ link: GroupContextLink, expectedRevision: UUID?, commit: ConversationCommitGuard) throws {
        try save(link, expectedRevision: expectedRevision, checksRevision: true, commit: commit)
    }
    private func save(_ link: GroupContextLink, expectedRevision: UUID?, checksRevision: Bool, commit: ConversationCommitGuard) throws {
        try link.validate()
        try lock.withLock {
            try withFileLock {
                var next = try Self.read(url)
                guard !checksRevision || next.reviewRevision == expectedRevision else { throw GroupContextLinkError.invalid }
                next.links.removeAll { $0.conversationID == link.conversationID }
                guard next.links.count < 50, !next.links.contains(where: { $0.id == link.id }) else { throw GroupContextLinkError.full }
                next.links.append(link)
                try commit { try write(next) }
            }
        }
    }
    public func remove(_ link: GroupContextLink) throws {
        try lock.withLock {
            try withFileLock {
                var next = try Self.read(url)
                guard next.links.contains(link) else { state = next; return }
                next.links.removeAll { $0 == link }
                try write(next)
            }
        }
    }

    /// Re-read under the same cross-process lock as consent saves. A host may
    /// have opened before another host created a link, so its cache is not a
    /// complete list of grants affected by an authority change.
    @discardableResult public func removeAll(matching scope: GroupContextLinkRevocationScope) throws -> [GroupContextLink] {
        try lock.withLock {
            try withFileLock {
                var next = try Self.read(url)
                let removed = next.links.filter { scope.contains($0) }
                next.links.removeAll { scope.contains($0) }
                next.reviewRevision = UUID()
                try write(next)
                return removed
            }
        }
    }

    /// The returned fence must remain alive until the corresponding authority
    /// write completes, including errors and cancellation. Process exit releases it.
    public func beginAuthorityMutation(matching scope: GroupContextLinkRevocationScope) throws
        -> (removed: [GroupContextLink], fence: GroupContextAuthorityMutation) {
        try lock.withLock {
            let fence = try acquireFileLock()
            do {
                var next = try Self.read(url)
                let removed = next.links.filter { scope.contains($0) }
                next.links.removeAll { scope.contains($0) }
                next.reviewRevision = UUID()
                try write(next)
                return (removed, fence)
            } catch {
                fence.close()
                throw error
            }
        }
    }

    /// A stable lock coordinates participating local hosts. Never wait on the
    /// main thread for another process that may be suspended or crashed.
    private func withFileLock<Value>(_ operation: () throws -> Value) throws -> Value {
        let fence = try acquireFileLock()
        defer { fence.close() }
        return try operation()
    }
    private func acquireFileLock() throws -> GroupContextAuthorityMutation {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw GroupContextLinkError.unavailable }
        defer { Darwin.close(parent) }
        let fd = openat(parent, url.lastPathComponent + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw GroupContextLinkError.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw GroupContextLinkError.unavailable
        }
        return GroupContextAuthorityMutation(descriptor: fd)
    }
    private func write(_ next: State) throws {
        let data = try JSONEncoder().encode(next)
        guard data.count <= 262_144 else { throw GroupContextLinkError.full }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        state = next
    }
}
