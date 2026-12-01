import CryptoKit
import Foundation

/// The account which can adopt pending workflow events in this workspace.
/// Callers must first confirm the local workspace or the current signed-in
/// account. Only comparison metadata is written here.
public struct WorkflowRecoveryAccountAuthority: Sendable {
    public struct Observation: Codable, Equatable, Sendable {
        fileprivate let version: Int
        fileprivate let accountDigest: String?
        fileprivate let loginRevision: UUID?
        fileprivate let revision: UUID

        public var activeRevision: UUID? { accountDigest == nil ? nil : revision }
        public var activeLoginRevision: UUID? { accountDigest == nil ? nil : loginRevision }
    }

    private let url: URL

    public init(url: URL) { self.url = url }

    public func observe() throws -> Observation? {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) { try read() }
    }

    /// Snapshot the file before waiting for account restoration or Keychain.
    /// A change during that suspension must never reactivate the old scope.
    public func activate(accountID: String, loginRevision: UUID?, after observed: Observation?,
                         newRevision: UUID = UUID()) throws -> UUID? {
        guard !accountID.isEmpty, accountID.utf8.count <= 1_024,
              loginRevision != nil || accountID == "local" else { throw CancellationError() }
        let digest = Self.digest(accountID)
        return try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
            let latest = try read()
            guard latest == observed else { throw CancellationError() }
            if let latest, let owner = latest.accountDigest {
                guard owner == digest, latest.loginRevision == loginRevision else { return nil }
                return latest.revision
            }
            let next = Observation(version: 1, accountDigest: digest, loginRevision: loginRevision, revision: newRevision)
            try save(next)
            return next.revision
        }
    }

    public func revoke() throws {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
            try save(.init(version: 1, accountDigest: nil, loginRevision: nil, revision: UUID()))
        }
    }

    public func revokeAndObserve() throws -> (previous: Observation?, tombstone: Observation) {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
            let previous = try? read()
            let tombstone = Observation(version: 1, accountDigest: nil, loginRevision: nil, revision: UUID())
            try save(tombstone)
            return (previous, tombstone)
        }
    }

    public func authorizedRevision(accountID: String, loginRevision: UUID) throws -> UUID? {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
            guard let current = try read(), current.loginRevision == loginRevision,
                  current.accountDigest == Self.digest(accountID) else { return nil }
            return current.revision
        }
    }

    /// Keep the same scope current through the synchronous journal write.
    public func commit(revision: UUID, expiresAt: Date?, operation: () throws -> Void) throws {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
            guard let current = try read(), current.accountDigest != nil, current.revision == revision,
                  expiresAt.map({ $0 > Date() }) ?? true else { throw CancellationError() }
            try operation()
        }
    }

    private func read() throws -> Observation? {
        guard let bytes = try AgentWorkflowSafePersistence.read(url, maximumBytes: 4_096, fileManager: .default) else {
            return nil
        }
        let state = try JSONDecoder().decode(Observation.self, from: bytes)
        guard state.version == 1, state.accountDigest != nil || state.loginRevision == nil,
              state.accountDigest.map({ $0.utf8.count == 64 }) ?? true else {
            throw AgentWorkflowError.malformed("workflow recovery account")
        }
        return state
    }

    private func save(_ observation: Observation) throws {
        try AgentWorkflowSafePersistence.write(JSONEncoder().encode(observation), to: url, fileManager: .default)
    }

    private static func digest(_ accountID: String) -> String {
        SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
