import Foundation

/// A short-lived, host-owned fence issued after an exact durable binding lookup.
/// Repository mutations revoke it before changing ownership or uniqueness.
/// Operations under this lock must be synchronous and must not call the repository.
public final class ConversationBindingLease: @unchecked Sendable {
    public let conversationID: UUID
    public let binding: DirectConversationAgentBinding
    public let legacyHiddenAt: Date?
    public let recreationToken: UUID?
    private let lock = NSLock()
    private var active = true

    public init(conversationID: UUID, binding: DirectConversationAgentBinding, legacyHiddenAt: Date? = nil, recreationToken: UUID? = nil) {
        self.conversationID = conversationID
        self.binding = binding
        self.legacyHiddenAt = legacyHiddenAt
        self.recreationToken = recreationToken
    }

    public var isActive: Bool { lock.withLock { active } }
    public func close() { lock.withLock { active = false } }

    public func withValidBinding<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard active else { throw CancellationError() }
            try Task.checkCancellation()
            return try operation()
        }
    }
}

public typealias ConversationUnreadReadFence = @Sendable (_ operation: (ConversationUnreadState) throws -> Void) throws -> Void

/// A live read projection, not an execution grant. Repository-backed instances
/// validate their owner and fetch current durable state around each operation.
public final class ConversationUnreadObservation: @unchecked Sendable {
    public let conversationID: UUID
    public let binding: DirectConversationAgentBinding
    public let legacyHiddenAt: Date?
    public let ownerEpoch: Int?
    /// Stable only while this database file and owner incarnation remain live.
    public let ownerVersion: String?
    private let lock = NSRecursiveLock()
    private var value: ConversationUnreadState?
    private let readFence: ConversationUnreadReadFence?

    public init(conversationID: UUID, binding: DirectConversationAgentBinding, legacyHiddenAt: Date?, state: ConversationUnreadState,
                ownerEpoch: Int? = nil, ownerVersion: String? = nil, readFence: ConversationUnreadReadFence? = nil) {
        self.conversationID = conversationID; self.binding = binding
        self.legacyHiddenAt = legacyHiddenAt; value = state; self.ownerEpoch = ownerEpoch; self.ownerVersion = ownerVersion; self.readFence = readFence
    }

    public var isActive: Bool { lock.withLock { value != nil } }
    public func close() { lock.withLock { value = nil } }

    /// The operation must not suspend, acquire another observation, or call its
    /// repository. The guard may synchronously save its own separate store.
    public func withReadState<Value>(_ operation: (ConversationUnreadState) throws -> Value) throws -> Value {
        try lock.withLock {
            try Task.checkCancellation()
            guard let value else { throw CancellationError() }
            guard let readFence else { return try operation(value) }
            var result: Value?
            var entered = false
            do {
                try readFence { current in
                    entered = true
                    result = try operation(current)
                }
            } catch {
                if !entered, error is CancellationError { self.value = nil }
                throw error
            }
            guard let result else { throw CancellationError() }
            return result
        }
    }

    /// Require a repository-backed observation for effects that depend on
    /// current cross-process ownership, rather than an in-memory projection.
    public func withDurableReadState<Value>(_ operation: (ConversationUnreadState) throws -> Value) throws -> Value {
        guard readFence != nil, ownerEpoch != nil, ownerVersion != nil else { throw CancellationError() }
        return try withReadState(operation)
    }

    /// Repository publication plumbing. Recursive locking lets the repository
    /// hold all projections around its SQL transaction and then publish together.
    public func withPublicationLock<Value>(_ operation: () throws -> Value) rethrows -> Value {
        try lock.withLock(operation)
    }
    public func publish(_ state: ConversationUnreadState) {
        lock.withLock { if value != nil { value = state } }
    }
}
