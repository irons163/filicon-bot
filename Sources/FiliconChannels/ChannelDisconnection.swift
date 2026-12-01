import Foundation
import FiliconDomain

/// Created only by ChannelService from its current store, never from model data.
/// Public fields are safe approval metadata; credentials and message bodies stay private.
public struct ChannelDisconnection: Sendable, Equatable {
    public let agentID: UUID
    public var ownerAccountID: String { connection.authorizationAccountID }
    public let connectionID: UUID
    public let platform: String
    public let displayName: String
    public let accountLabel: String
    public let enabled: Bool
    public let inboundCount: Int
    public let deliveryCount: Int
    public let pendingDeliveryCount: Int
    public let failureCount: Int
    let revision: UUID
    let connection: ChannelConnection

    init(agentID: UUID, connection: ChannelConnection, revision: UUID,
         inboundCount: Int, deliveryCount: Int, pendingDeliveryCount: Int, failureCount: Int) {
        self.agentID = agentID; self.connection = connection; self.revision = revision
        connectionID = connection.id; platform = connection.connectorID
        displayName = connection.displayName; accountLabel = connection.accountLabel; enabled = connection.enabled
        self.inboundCount = inboundCount; self.deliveryCount = deliveryCount
        self.pendingDeliveryCount = pendingDeliveryCount; self.failureCount = failureCount
    }
}

public enum ChannelDisconnectionError: String, LocalizedError, Sendable {
    case invalid = "Channel disconnection requires only target channel, action disconnect and platform slack or discord."
    case unavailable = "No channel connection owned by this agent is available for that platform."
    case ambiguous = "This agent has multiple connections on that platform. Choose the exact connection in Channels instead."
    case stale = "Channel data changed while awaiting approval. Request approval again."
    public var errorDescription: String? { rawValue }
}

/// Stop/account switches revoke pending proposals through the synchronous save.
public final class ChannelDisconnectionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var receipts: [ChannelDisconnection] = []
    private let parent: ChannelDisconnectionLifetime?
    private let executionFence: (any SynchronousExecutionFence)?
    public init(parent: ChannelDisconnectionLifetime? = nil, executionFence: (any SynchronousExecutionFence)? = nil) {
        self.parent = parent; self.executionFence = executionFence
    }
    public func close() { lock.withLock { active = false } }
    public func check() throws {
        try combinedExecutionFence()?.check()
        try withActive { }
    }
    public func committed(_ change: ChannelDisconnection) -> Bool { lock.withLock { receipts.contains(change) } }
    private func combinedExecutionFence() throws -> (any SynchronousExecutionFence)? {
        let ancestor = try parent?.combinedExecutionFence()
        guard let executionFence else { return ancestor }
        return try ancestor.map { try $0.combining(executionFence) } ?? executionFence
    }
    private func withActive<Value>(_ operation: () throws -> Value) throws -> Value {
        func own() throws -> Value {
            try lock.withLock {
                guard active else { throw CancellationError() }
                try Task.checkCancellation()
                return try operation()
            }
        }
        if let parent { return try parent.withActive { try own() } }
        return try own()
    }
    func commit(_ change: ChannelDisconnection, operation: () throws -> Void) throws {
        let executionFence = try combinedExecutionFence()
        try withActive {
            if let executionFence { try executionFence.commit(operation) }
            else { try operation() }
            receipts.append(change)
        }
    }
}
