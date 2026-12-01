import Foundation
import FiliconDomain

/// A host-supplied, revocable execution fence. It can only add restrictions to
/// an execution lease and is retained by all inherited child leases.
public final class AgentWorkflowExternalFence: @unchecked Sendable, Hashable {
    private let guardCommit: @Sendable (_ operation: () throws -> Void) throws -> Void
    public init(_ guardCommit: @escaping @Sendable (_ operation: () throws -> Void) throws -> Void) {
        self.guardCommit = guardCommit
    }
    public static func == (lhs: AgentWorkflowExternalFence, rhs: AgentWorkflowExternalFence) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    fileprivate func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        var value: Result<Value, any Error>?
        var invoked = false
        try guardCommit {
            guard !invoked else { throw CancellationError() }
            invoked = true; value = .success(try operation())
        }
        guard let value else { throw CancellationError() }
        return try value.get()
    }
}

/// Lifecycle fencing, NOT a tool permission or persisted account grant.
/// Hosts suspend synchronously before an account transition so work waiting in
/// another actor cannot capture a new lease until that transition has finished.
public final class AgentWorkflowExecutionScope: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var suspensionCount = 0

    public init() {}

    public struct Lease: Hashable, Sendable {
        private struct Ticket: Hashable, Sendable {
            let scope: AgentWorkflowExecutionScope
            let generation: UInt64

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.scope === rhs.scope && lhs.generation == rhs.generation
            }
            func hash(into hasher: inout Hasher) {
                hasher.combine(ObjectIdentifier(scope)); hasher.combine(generation)
            }
        }
        private struct PersonaTicket: Hashable, Sendable {
            let fence: AgentPersonaFence
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.fence === rhs.fence }
            func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(fence)) }
        }
        private let tickets: [Ticket]
        private let personaTickets: [PersonaTicket]
        private let externalFence: AgentWorkflowExternalFence?

        private init(tickets: [Ticket], personaTickets: [PersonaTicket], externalFence: AgentWorkflowExternalFence?) {
            self.tickets = tickets; self.personaTickets = personaTickets; self.externalFence = externalFence
        }

        /// Preserve two independently admitted lifetimes (for example a
        /// workflow run and the host account) without recapturing either.
        public func inheriting(_ other: Lease) throws -> Lease {
            var combined = tickets
            for ticket in other.tickets where !combined.contains(ticket) { combined.append(ticket) }
            var personas = personaTickets
            for ticket in other.personaTickets where !personas.contains(ticket) { personas.append(ticket) }
            if let externalFence, let otherFence = other.externalFence, externalFence !== otherFence { throw CancellationError() }
            let result = Lease(tickets: combined, personaTickets: personas, externalFence: externalFence ?? other.externalFence)
            try result.check()
            return result
        }

        fileprivate init(scope: AgentWorkflowExecutionScope, generation: UInt64, inherited: Lease?) {
            let current = Ticket(scope: scope, generation: generation)
            var tickets = inherited?.tickets ?? []
            if !tickets.contains(current) { tickets.append(current) }
            self.tickets = tickets
            self.personaTickets = inherited?.personaTickets ?? []
            self.externalFence = inherited?.externalFence
        }

        public func inheriting(_ fence: AgentWorkflowExternalFence) throws -> Lease {
            if let externalFence, externalFence !== fence { throw CancellationError() }
            let result = Lease(tickets: tickets, personaTickets: personaTickets, externalFence: fence)
            try result.check()
            return result
        }

        func withPersonaFence(_ fence: AgentPersonaFence) throws -> Lease {
            try withPersonaFences([fence])
        }

        func withPersonaFences(_ fences: [AgentPersonaFence]) throws -> Lease {
            let result = Lease(tickets: tickets, personaTickets: personaTickets + fences.map { .init(fence: $0) }, externalFence: externalFence)
            try result.check()
            return result
        }

        public func check() throws {
            try commit {}
        }

        public var isActive: Bool {
            (try? withScopeLocks {
                guard tickets.allSatisfy({ $0.scope.suspensionCount == 0 && $0.scope.generation == $0.generation }) else { return false }
                return try AgentPersonaFence.withFences(personaTickets.map(\.fence)) { try withExternal { true } }
            }) ?? false
        }

        /// Hold all scope locks through a final synchronous state save. The
        /// operation must not call capture, check, or lifecycle mutation again.
        public func commit<Value>(_ operation: () throws -> Value) throws -> Value {
            try withScopeLocks {
                try Task.checkCancellation()
                guard tickets.allSatisfy({ $0.scope.suspensionCount == 0 && $0.scope.generation == $0.generation }) else {
                    throw CancellationError()
                }
                return try AgentPersonaFence.withFences(personaTickets.map(\.fence)) { try withExternal(operation) }
            }
        }

        /// AgentService already writes this store under the persona locks. Add
        /// its store to the same ordered lock set instead of locking it twice.
        func commitHoldingStore<Value>(_ store: URL, _ operation: () throws -> Value) throws -> Value {
            try withScopeLocks {
                try Task.checkCancellation()
                guard tickets.allSatisfy({ $0.scope.suspensionCount == 0 && $0.scope.generation == $0.generation }) else {
                    throw CancellationError()
                }
                return try AgentPersonaFence.withFences(personaTickets.map(\.fence), addingStore: store) { try withExternal(operation) }
            }
        }

        private func withExternal<Value>(_ operation: () throws -> Value) throws -> Value {
            if let externalFence { return try externalFence.commit(operation) }
            return try operation()
        }

        private func withScopeLocks<Value>(_ operation: () throws -> Value) rethrows -> Value {
            var unique: [ObjectIdentifier: AgentWorkflowExecutionScope] = [:]
            for ticket in tickets { unique[ObjectIdentifier(ticket.scope)] = ticket.scope }
            let scopes = unique.values.sorted {
                UInt(bitPattern: ObjectIdentifier($0)) < UInt(bitPattern: ObjectIdentifier($1))
            }
            for scope in scopes { scope.lock.lock() }
            defer { for scope in scopes.reversed() { scope.lock.unlock() } }
            return try operation()
        }
    }

    /// An upstream dispatch fence supplements this scope; it never replaces it.
    public func capture(inheriting lease: Lease? = nil) throws -> Lease {
        try Task.checkCancellation()
        let captured = try lock.withLock {
            guard suspensionCount == 0 else { throw CancellationError() }
            return Lease(scope: self, generation: generation, inherited: lease)
        }
        try captured.check()
        return captured
    }

    /// Revokes every captured lease, including dispatches not yet in the runtime.
    public func invalidate() { lock.withLock { generation &+= 1 } }

    public func suspend() {
        lock.withLock { generation &+= 1; suspensionCount += 1 }
    }

    /// Balance each suspension. Only future captures become valid after the
    /// last overlapping transition finishes; old leases stay revoked.
    public func resume() { lock.withLock { if suspensionCount > 0 { suspensionCount -= 1 } } }
}

extension AgentWorkflowExecutionScope.Lease: SynchronousExecutionFence {
    public func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence {
        guard let other = other as? Self else { throw CancellationError() }
        return try inheriting(other)
    }
}
