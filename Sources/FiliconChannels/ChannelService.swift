import Foundation

public protocol ChannelConnector: Sendable {
    var descriptor: ChannelConnectorDescriptor { get }
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error>
    func send(
        _ message: ChannelOutbound,
        to address: ChannelAddress,
        connection: ChannelConnection,
        idempotencyKey: UUID
    ) async throws
    func profile(connection: ChannelConnection) async throws -> ChannelProfile?
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo]
    func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws
    func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws
}

public extension ChannelConnector {
    func profile(connection: ChannelConnection) async throws -> ChannelProfile? { nil }
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo] {
        throw ChannelServiceError.unsupportedCapability("conversation names")
    }
    func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        throw ChannelServiceError.unsupportedCapability("reactions")
    }
    func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        throw ChannelServiceError.unsupportedCapability("reactions")
    }
}

private struct ChannelPersistentState: Codable, Sendable {
    var schemaVersion = 1
    var connections: [ChannelConnection] = []
    var inbound: [ChannelEnvelope] = []
    var deliveries: [ChannelDelivery] = []
    var failureWakes: [ChannelFailureWake] = []
    // Absent in legacy files. Versions are persisted with configuration writes
    // so restored publications cannot follow a replacement connection (or ABA).
    var publicationRevisions: [String: UUID]? = nil
    var failureFollowUps: [ChannelFailureFollowUp]? = nil
    var inboundReceipts: [ChannelInboundReceipt]? = nil
    var inboundRuns: [ChannelInboundRun]? = nil
    var inboundRedrives: [ChannelInboundRedriveRecord]? = nil
}

public actor ChannelService {
    public static let maximumMessageCharacters = 8_000
    public static let maximumAttempts = 3
    public static let maximumRetainedInboundEvents = 10_000
    public static let maximumAttachmentCount = 64
    public static let maximumTotalAttachmentBytes: Int64 = 100 * 1_024 * 1_024

    private let storeURL: URL
    private let newDeliveryID: @Sendable () -> UUID
    private var state: ChannelPersistentState
    private var persistedState: ChannelPersistentState
    private var connectors: [String: any ChannelConnector] = [:]
    private var connectorRevisions: [String: UUID] = [:]
    private struct Listener {
        let token: UUID
        let task: Task<Void, Never>
        let onInbound: @Sendable (ChannelEnvelope) async -> Void
    }
    private var listeners: [UUID: Listener] = [:]
    // Process-local fences: replacing a configuration, including remove/recreate
    // with the same ID, must invalidate suspended profile requests.
    private var connectionRevisions: [UUID: UUID] = [:]
    private var profileRequests: [UUID: UUID] = [:]
    private var conversationNameScopes: [UUID: ChannelConversationNameScope] = [:]
    private var sendingDeliveryIDs: Set<UUID> = []
    // Approval snapshots cover counts as well as configuration, including ABA
    // edits. This is a process-local fence, not cross-process compare-and-swap.
    private var storageRevision = UUID()
    private let publicationIssuerID = UUID()
    private var inboundAdmissions: [WeakChannelInboundAdmission] = []
    private var inboundRedrives: [WeakChannelInboundRedrive] = []

    public init(storeURL: URL, newDeliveryID: @escaping @Sendable () -> UUID = { UUID() },
                now: @Sendable () -> Date = { Date() }) throws {
        self.storeURL = storeURL
        self.newDeliveryID = newDeliveryID
        if FileManager.default.fileExists(atPath: storeURL.path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            state = try decoder.decode(ChannelPersistentState.self, from: Data(contentsOf: storeURL))
            for delivery in state.deliveries {
                if let origin = delivery.origin {
                    guard let authorization = delivery.authorization,
                          origin.isConsistent(agentID: authorization.agentID, outbound: delivery.outbound) else {
                        throw ChannelServiceError.invalidEnvelope
                    }
                }
            }
            let followUps = state.failureFollowUps ?? []
            let wakes = state.failureWakes
            guard followUps.count <= state.deliveries.count,
                  Set(followUps.map(\.id)).count == followUps.count,
                  Set(followUps.map(\.deliveryID)).count == followUps.count else { throw ChannelServiceError.invalidEnvelope }
            for followUp in followUps {
                guard let delivery = state.deliveries.first(where: { $0.id == followUp.deliveryID }),
                      followUp.isConsistent(with: delivery),
                      followUp.status != .running || wakes.contains(where: {
                          $0.id == followUp.id && $0.deliveryID == followUp.deliveryID && $0.connectionID == followUp.connectionID
                      }) else { throw ChannelServiceError.invalidEnvelope }
            }
            // A crashed model may already have published. Never silently replay
            // an ambiguous run or represent a restored spinner as still live.
            if var values = state.failureFollowUps {
                let date = now()
                guard date.timeIntervalSince1970.isFinite else { throw ChannelServiceError.invalidEnvelope }
                for index in values.indices where values[index].status == .running {
                    values[index].status = .interrupted
                    values[index].finishedAt = max(date, values[index].startedAt)
                }
                state.failureFollowUps = values
            }
            let receipts = state.inboundReceipts ?? []
            let acceptedEnvelopes = state.inbound
            guard receipts.count <= state.inbound.count,
                  Set(receipts.map(\.envelopeID)).count == receipts.count,
                  receipts.allSatisfy({ receipt in
                      let matches = acceptedEnvelopes.filter { $0.id == receipt.envelopeID }
                      return matches.count == 1 && matches.first.map(receipt.isConsistent(with:)) == true
                  }) else { throw ChannelServiceError.invalidEnvelope }
            if var values = state.inboundRuns {
                let date = now()
                let redrives = state.inboundRedrives ?? []
                guard values.count <= receipts.count + redrives.count, date.timeIntervalSince1970.isFinite,
                      Set(values.map(\.id)).count == values.count,
                      Set(values.map(\.id)).isDisjoint(with: Set(values.map(\.messageID))) else { throw ChannelServiceError.invalidEnvelope }
                try Self.validateInboundRedrives(redrives, runs: values)
                for index in values.indices {
                    guard values[index].startedAt.timeIntervalSince1970.isFinite,
                          values[index].id != values[index].messageID,
                          receipts.contains(values[index].receipt),
                          values[index].status == .running
                            ? values[index].finishedAt == nil
                            : values[index].finishedAt.map({ $0.timeIntervalSince1970.isFinite && $0 >= values[index].startedAt }) == true
                    else { throw ChannelServiceError.invalidEnvelope }
                    if values[index].status == .running {
                        values[index].status = .interrupted
                        values[index].finishedAt = max(date, values[index].startedAt)
                    }
                }
                state.inboundRuns = values
            } else if state.inboundRedrives?.isEmpty == false {
                throw ChannelServiceError.invalidEnvelope
            }
            for index in state.deliveries.indices where state.deliveries[index].status == .sending {
                state.deliveries[index].status = .retrying
            }
            try Self.save(state, to: storeURL)
        } else {
            state = .init()
        }
        persistedState = state
    }

    deinit { for listener in listeners.values { listener.task.cancel() } }

    public func register(_ connector: any ChannelConnector) {
        for connection in state.connections where connection.connectorID == connector.descriptor.id {
            conversationNameScopes.removeValue(forKey: connection.id)?.close()
        }
        retireInboundAdmissions { $0.envelope.address.platform == connector.descriptor.id }
        connectors[connector.descriptor.id] = connector
        connectorRevisions[connector.descriptor.id] = UUID()
    }

    public func connectorDescriptors() -> [ChannelConnectorDescriptor] {
        connectors.values.map(\.descriptor).sorted { $0.displayName < $1.displayName }
    }

    @discardableResult
    public func saveConnection(_ connection: ChannelConnection) throws -> ChannelConnection {
        guard let connectorID = ChannelCompatibility.safePlatformIdentifier(connection.connectorID),
              connection.secretReference.hasPrefix("keychain://channels/"),
              connection.secretReference.count > "keychain://channels/".count else {
            throw ChannelServiceError.invalidConnection
        }
        var connection = connection
        conversationNameScopes.removeValue(forKey: connection.id)?.close()
        connection.displayName = ChannelCompatibility.normalizedLabel(connection.displayName, platform: connectorID)
        if let index = state.connections.firstIndex(where: { $0.id == connection.id }) {
            state.connections[index] = connection
        } else {
            state.connections.append(connection)
        }
        advancePublicationRevision(connectionID: connection.id)
        try persist()
        connectionRevisions[connection.id] = UUID()
        // A listener captured the old credentials/configuration. The caller can
        // explicitly start the saved configuration after this durable write.
        stop(connectionID: connection.id)
        return connection
    }

    public func connections() -> [ChannelConnection] {
        state.connections.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Directory reads cannot follow replacement credentials or a connection
    /// edited away and back while the API request is suspended.
    public func conversations(connectionID: UUID, accountID: String) async throws -> [ChannelConversationInfo] {
        guard let connection = state.connections.first(where: { $0.id == connectionID }),
              connection.enabled, connection.authorizationAccountID == accountID,
              connection.connectorID == "slack",
              let connector = connectors[connection.connectorID] else { throw ChannelServiceError.invalidConnection }
        let revision = connectionRevisions[connectionID], connectorRevision = connectorRevisions[connection.connectorID]
        let values = try await connector.conversations(connection: connection)
        try Task.checkCancellation()
        guard connectionRevisions[connectionID] == revision,
              connectorRevisions[connection.connectorID] == connectorRevision,
              let current = state.connections.first(where: { $0.id == connectionID }),
              current.enabled, current.authorizationAccountID == accountID,
              current.secretReference == connection.secretReference, current.accountLabel == connection.accountLabel else {
            throw CancellationError()
        }
        let configured = Set(connection.accountLabel.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        guard values.count <= 50, Set(values.map(\.id)).count == values.count,
              values.allSatisfy({ configured.contains($0.id) && $0.id.range(of: #"^[CG][A-Z0-9]+$"#, options: .regularExpression) != nil
                  && $0.id.utf8.count <= 80 && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  && $0.name.count <= 80 && $0.name.utf8.count <= 320
                  && $0.name.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw ChannelServiceError.invalidEnvelope }
        return values.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
    }

    /// One bounded directory read for all names in a proposal. A model never
    /// chooses the account, credentials or a different agent's connection.
    public func resolveConversationNames(_ names: [String], agentID: UUID, accountID: String) async throws -> [ChannelConversationNameResolution] {
        guard !names.isEmpty, names.count <= 8, names.allSatisfy(ChannelConversationNameResolution.accepts) else {
            throw ChannelConversationNameError.notFound
        }
        let matches = state.connections.filter {
            $0.connectorID == "slack" && $0.enabled && $0.agentID == agentID && $0.authorizationAccountID == accountID
        }
        guard matches.count == 1, let connection = matches.first else {
            throw matches.isEmpty ? ChannelConversationNameError.unavailable : .ambiguous
        }
        let scope = conversationNameScopes[connection.id] ?? ChannelConversationNameScope()
        conversationNameScopes[connection.id] = scope
        let values = try await conversations(connectionID: connection.id, accountID: accountID)
        return try scope.commit {
            try Array(Set(names)).sorted().map { name in
                let matching = values.filter { $0.name == String(name.dropFirst()) }
                guard matching.count == 1, let value = matching.first else {
                    throw matching.isEmpty ? ChannelConversationNameError.notFound : .ambiguous
                }
                return .init(requestedName: name, channelID: value.id, connection: connection, scope: scope)
            }
        }
    }

    public func verifyOwnCredential(agentID: UUID, accountID: String, platform: String) async throws -> String {
        guard ["slack", "discord"].contains(platform) else { return "unsupported" }
        let matches = state.connections.filter {
            $0.agentID == agentID && $0.authorizationAccountID == accountID && $0.connectorID == platform
        }
        guard matches.count == 1, let connection = matches.first else {
            return matches.isEmpty ? "not_configured" : "ambiguous"
        }
        guard connection.enabled else { return "disabled" }
        guard let connector = connectors[platform] else { return "unavailable" }
        let revision = connectionRevisions[connection.id]
        let verified: Bool
        do { verified = try await connector.profile(connection: connection) != nil }
        catch is CancellationError { throw CancellationError() }
        catch { verified = false }
        try Task.checkCancellation()
        let currentMatches = state.connections.filter {
            $0.agentID == agentID && $0.authorizationAccountID == accountID && $0.connectorID == platform
        }
        guard connectionRevisions[connection.id] == revision,
              currentMatches.count == 1, currentMatches.contains(where: {
                  $0.id == connection.id && $0.enabled && $0.agentID == agentID
                      && $0.authorizationAccountID == accountID && $0.secretReference == connection.secretReference
              }) else {
            return "stale"
        }
        return verified ? "authenticated" : "unverified"
    }

    /// Host credential commits must revalidate and perform their synchronous
    /// write without an actor hop between them. Never run network work here.
    public func withCredentialSnapshot<Result: Sendable>(
        _ operation: @Sendable ([ChannelConnection]) throws -> Result
    ) rethrows -> Result {
        try operation(state.connections)
    }

    public func commitCredential<Result: Sendable>(
        connectionID: UUID,
        _ operation: @Sendable ([ChannelConnection]) throws -> (result: Result, changed: Bool)
    ) throws -> Result {
        // Invalidate scoped pending delivery authority durably BEFORE a token
        // can change. A failed/no-op credential attempt conservatively retires
        // that authority too. Persistence failure prevents the credential write.
        // Legacy human queue entries keep their existing configuration policy.
        if state.deliveries.contains(where: {
            $0.connectionID == connectionID && $0.authorization != nil
                && [.queued, .retrying, .sending].contains($0.status)
        }) {
            advancePublicationRevision(connectionID: connectionID)
            try persist()
        }
        // Even without a queued row, a throwing/no-op credential writer can
        // retire a suspended proposal or profile request. This local fence is
        // advanced before entering the writer, not only on its success path.
        connectionRevisions[connectionID] = UUID()
        conversationNameScopes.removeValue(forKey: connectionID)?.close()
        retireInboundAdmissions { $0.receipt.connectionID == connectionID }
        let outcome = try operation(state.connections)
        if outcome.changed {
            profileRequests[connectionID] = nil
            let callback = listeners[connectionID]?.onInbound
            stop(connectionID: connectionID)
            if let callback,
               let connection = state.connections.first(where: { $0.id == connectionID }),
               connection.enabled, let connector = connectors[connection.connectorID] {
                launchListener(connection: connection, connector: connector, onInbound: callback)
            }
        }
        return outcome.result
    }

    public func proposeDisconnection(agentID: UUID, platform: String, accountID: String = "local") throws -> ChannelDisconnection {
        guard ["slack", "discord"].contains(platform) else { throw ChannelDisconnectionError.invalid }
        let matches = state.connections.filter {
            $0.agentID == agentID && $0.connectorID == platform && $0.authorizationAccountID == accountID
        }
        guard let connection = matches.first else { throw ChannelDisconnectionError.unavailable }
        guard matches.count == 1 else { throw ChannelDisconnectionError.ambiguous }
        let deliveries = state.deliveries.filter { $0.connectionID == connection.id }
        return .init(agentID: agentID, connection: connection, revision: storageRevision,
            inboundCount: state.inbound.filter { $0.connectionID == connection.id }.count,
            deliveryCount: deliveries.count,
            pendingDeliveryCount: deliveries.filter { [.queued, .retrying, .sending].contains($0.status) }.count,
            failureCount: state.failureWakes.filter { $0.connectionID == connection.id }.count)
    }

    public func applyDisconnection(_ change: ChannelDisconnection, lifetime: ChannelDisconnectionLifetime) throws {
        try lifetime.commit(change) {
            guard storageRevision == change.revision,
                  state.connections.first(where: { $0.id == change.connectionID }) == change.connection,
                  change.connection.agentID == change.agentID else { throw ChannelDisconnectionError.stale }
            _ = try removeConnection(id: change.connectionID)
        }
    }

    @discardableResult
    public func refreshProfile(connectionID: UUID) async throws -> ChannelProfile? {
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else { throw ChannelServiceError.unknownConnection(connectionID) }
        guard let connector = connectors[connection.connectorID] else { throw ChannelServiceError.unknownConnector(connection.connectorID) }
        let revision = connectionRevisions[connectionID]
        let request = UUID()
        profileRequests[connectionID] = request
        defer { if profileRequests[connectionID] == request { profileRequests[connectionID] = nil } }
        let value = try await connector.profile(connection: connection)
        try Task.checkCancellation()
        guard let index = state.connections.firstIndex(where: { $0.id == connectionID }) else {
            throw ChannelServiceError.unknownConnection(connectionID)
        }
        guard connectionRevisions[connectionID] == revision, profileRequests[connectionID] == request else {
            throw CancellationError()
        }
        // Merge only the remote profile; retain cursor/activity updates accepted
        // while the remote call was in flight. Never retain an index across await.
        conversationNameScopes.removeValue(forKey: connectionID)?.close()
        state.connections[index].profile = value
        state.connections[index].accountID = value?.workspaceID ?? value?.id
        advancePublicationRevision(connectionID: connectionID)
        try persist()
        return value
    }

    public func setReaction(_ emoji: String, eventID: String, address: ChannelAddress, connectionID: UUID, removing: Bool = false) async throws {
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else { throw ChannelServiceError.unknownConnection(connectionID) }
        guard let connector = connectors[connection.connectorID] else { throw ChannelServiceError.unknownConnector(connection.connectorID) }
        if removing { try await connector.removeReaction(emoji, eventID: eventID, address: address, connection: connection) }
        else { try await connector.addReaction(emoji, eventID: eventID, address: address, connection: connection) }
    }

    public func setConnectionEnabled(id: UUID, enabled: Bool) throws {
        guard let index = state.connections.firstIndex(where: { $0.id == id }) else { throw ChannelServiceError.unknownConnection(id) }
        conversationNameScopes.removeValue(forKey: id)?.close()
        state.connections[index].enabled = enabled
        advancePublicationRevision(connectionID: id)
        try persist()
        connectionRevisions[id] = UUID()
        if !enabled { stop(connectionID: id) }
    }

    @discardableResult
    public func removeConnection(id: UUID) throws -> ChannelConnection {
        guard let value = state.connections.first(where: { $0.id == id }) else { throw ChannelServiceError.unknownConnection(id) }
        conversationNameScopes.removeValue(forKey: id)?.close()
        state.connections.removeAll { $0.id == id }
        state.inbound.removeAll { $0.connectionID == id }
        state.deliveries.removeAll { $0.connectionID == id }
        state.failureWakes.removeAll { $0.connectionID == id }
        state.failureFollowUps?.removeAll { $0.connectionID == id }
        state.inboundReceipts?.removeAll { $0.connectionID == id }
        state.inboundRuns?.removeAll { $0.receipt.connectionID == id }
        pruneInboundRedrives()
        state.publicationRevisions?[id.uuidString] = nil
        try persist()
        // Do not tear down the live connection if the deletion failed to save.
        connectionRevisions[id] = nil
        profileRequests[id] = nil
        stop(connectionID: id)
        return value
    }

    public func start(
        connectionID: UUID,
        onInbound: @escaping @Sendable (ChannelEnvelope) async -> Void
    ) throws {
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else {
            throw ChannelServiceError.unknownConnection(connectionID)
        }
        guard connection.enabled else { throw ChannelServiceError.disabledConnection(connectionID) }
        guard let connector = connectors[connection.connectorID] else {
            throw ChannelServiceError.unknownConnector(connection.connectorID)
        }
        stop(connectionID: connectionID)
        launchListener(connection: connection, connector: connector, onInbound: onInbound)
    }

    private func launchListener(
        connection: ChannelConnection, connector: any ChannelConnector,
        onInbound: @escaping @Sendable (ChannelEnvelope) async -> Void
    ) {
        let connectionID = connection.id
        let token = UUID()
        let task = Task { [weak self] in
            do {
                for try await envelope in connector.inbound(connection: connection) {
                    guard !Task.isCancelled else { return }
                    if await self?.ingestFromListener(envelope, connectionID: connectionID, token: token) == true {
                        await onInbound(envelope)
                    }
                }
            } catch {
                await self?.recordListenerFailure(connectionID: connectionID, token: token, error: error)
            }
            await self?.listenerFinished(connectionID: connectionID, token: token)
        }
        listeners[connectionID] = Listener(token: token, task: task, onInbound: onInbound)
    }

    public func stop(connectionID: UUID) {
        retireInboundAdmissions { $0.receipt.connectionID == connectionID }
        listeners.removeValue(forKey: connectionID)?.task.cancel()
    }

    @discardableResult
    public func ingest(_ envelope: ChannelEnvelope) throws -> Bool {
        guard state.connections.contains(where: { $0.id == envelope.connectionID }),
              !envelope.externalEventID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !envelope.address.channelID.isEmpty,
              !envelope.address.platform.isEmpty else {
            throw ChannelServiceError.invalidEnvelope
        }
        guard !state.inbound.contains(where: {
            $0.connectionID == envelope.connectionID && $0.externalEventID == envelope.externalEventID
        }) else { return false }
        state.inbound.append(envelope)
        if let connection = state.connections.first(where: { $0.id == envelope.connectionID }),
           connection.enabled, let agentID = connection.agentID,
           ["slack", "discord"].contains(connection.connectorID), connection.connectorID == envelope.address.platform {
            if state.inboundReceipts == nil { state.inboundReceipts = [] }
            let receipt = ChannelInboundReceipt(envelopeID: envelope.id, connectionID: connection.id,
                accountID: connection.authorizationAccountID, agentID: agentID,
                configurationRevision: publicationRevision(connectionID: connection.id))
            if receipt.isConsistent(with: envelope) { state.inboundReceipts?.append(receipt) }
        }
        if state.inbound.count > Self.maximumRetainedInboundEvents {
            state.inbound.removeFirst(state.inbound.count - Self.maximumRetainedInboundEvents)
            let retained = Set(state.inbound.map(\.id))
            state.inboundReceipts?.removeAll { !retained.contains($0.envelopeID) }
            state.inboundRuns?.removeAll { !retained.contains($0.receipt.envelopeID) }
            pruneInboundRedrives()
        }
        if let index = state.connections.firstIndex(where: { $0.id == envelope.connectionID }) {
            state.connections[index].cursor = envelope.cursor ?? state.connections[index].cursor
            state.connections[index].lastActivityAt = envelope.timestamp
        }
        try persist()
        return true
    }

    public func inboundEvents(connectionID: UUID? = nil) -> [ChannelEnvelope] {
        state.inbound.filter { connectionID == nil || $0.connectionID == connectionID }
    }

    public func inboundRuns() -> [ChannelInboundRun] { state.inboundRuns ?? [] }

    /// Read-only source resolution for a fresh local human card response. This
    /// never resumes/claims the old wake and never admits a delivery. Replaced
    /// routes, legacy imports, interrupted wakes, and expired receipts fail shut.
    public func inboundCardEnvelope(runID: UUID, messageID: UUID, conversationID: UUID,
                                    accountID: String, agentID: UUID) throws -> ChannelEnvelope {
        guard let run = state.inboundRuns?.first(where: { $0.id == runID }),
              run.status == .completed, run.messageID == messageID,
              run.conversationID == conversationID, run.receipt.accountID == accountID,
              run.receipt.agentID == agentID, inboundReceiptIsCurrent(run.receipt),
              let envelope = state.inbound.first(where: { $0.id == run.receipt.envelopeID }),
              run.receipt.isConsistent(with: envelope) else {
            throw CancellationError()
        }
        return envelope
    }

    /// Only envelopes accepted under the current own-agent configuration can
    /// start. Legacy imports, changed accounts, and already admitted rows skip.
    public func pendingInbound(accountID: String) -> [ChannelEnvelope] {
        state.inbound.filter { envelope in
            guard let receipt = state.inboundReceipts?.first(where: { $0.envelopeID == envelope.id }),
                  receipt.accountID == accountID, inboundReceiptIsCurrent(receipt),
                  !(state.inboundRuns ?? []).contains(where: { $0.receipt.envelopeID == envelope.id }) else { return false }
            return true
        }
    }

    public func prepareInbound(_ envelope: ChannelEnvelope, accountID: String,
                              invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        guard state.inbound.contains(envelope),
              let receipt = state.inboundReceipts?.first(where: { $0.envelopeID == envelope.id }),
              receipt.accountID == accountID, inboundReceiptIsCurrent(receipt),
              !(state.inboundRuns ?? []).contains(where: { $0.receipt.envelopeID == envelope.id }) else { throw CancellationError() }
        let admission = ChannelInboundAdmission(receipt: receipt, envelope: envelope,
            issuerID: publicationIssuerID, invalidate: invalidate)
        inboundAdmissions.removeAll { $0.value?.isActive != true }
        inboundAdmissions.append(.init(value: admission))
        return admission
    }

    public func claimInbound(_ admission: ChannelInboundAdmission, conversationID: UUID,
                             runID: UUID, messageID: UUID, at date: Date,
                             commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() }) throws -> ChannelInboundRun {
        try admission.check()
        guard date.timeIntervalSince1970.isFinite, runID != messageID, admission.issuerID == publicationIssuerID,
              state.inboundReceipts?.contains(admission.receipt) == true, admission.receipt.isConsistent(with: admission.envelope),
              inboundReceiptIsCurrent(admission.receipt), state.inbound.contains(admission.envelope),
              !(state.inboundRuns ?? []).contains(where: { $0.id == runID || $0.messageID == messageID
                  || $0.id == messageID || $0.messageID == runID || $0.receipt.envelopeID == admission.envelope.id }) else { throw CancellationError() }
        let run = ChannelInboundRun(id: runID, receipt: admission.receipt, conversationID: conversationID,
            messageID: messageID, startedAt: date, status: .running)
        try admission.withCurrent {
            try commit {
                if state.inboundRuns == nil { state.inboundRuns = [] }
                state.inboundRuns?.append(run)
                try persist()
            }
        }
        return run
    }

    public func isInboundCurrent(_ admission: ChannelInboundAdmission, run: ChannelInboundRun) -> Bool {
        admission.isActive && admission.issuerID == publicationIssuerID && inboundReceiptIsCurrent(admission.receipt)
            && admission.receipt == run.receipt && state.inbound.contains(admission.envelope)
            && state.inboundRuns?.contains(where: { $0 == run && $0.status == .running }) == true
    }

    public func finishInbound(_ run: ChannelInboundRun, status: ChannelInboundRun.Status, at date: Date) throws {
        guard status != .running, date.timeIntervalSince1970.isFinite,
              let index = state.inboundRuns?.firstIndex(where: { $0 == run && $0.status == .running }) else { return }
        state.inboundRuns?[index].status = status
        state.inboundRuns?[index].finishedAt = max(date, run.startedAt)
        try persist()
    }

    public func prepareInboundInterruption(_ admission: ChannelInboundAdmission, run: ChannelInboundRun,
                                          invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        try admission.check()
        guard isInboundCurrent(admission, run: run) else { throw CancellationError() }
        let fence = ChannelInboundAdmission(receipt: admission.receipt, envelope: admission.envelope,
            issuerID: publicationIssuerID, invalidate: invalidate)
        inboundAdmissions.removeAll { $0.value?.isActive != true }
        inboundAdmissions.append(.init(value: fence))
        return fence
    }

    public func reserveInboundRedrive(_ admission: ChannelInboundAdmission, run: ChannelInboundRun,
                                     invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundRedrive {
        try admission.check()
        inboundRedrives.removeAll { $0.value?.isActive != true }
        guard isInboundCurrent(admission, run: run),
              !(state.inboundRedrives ?? []).contains(where: { $0.originalRunID == run.id || $0.redriveRunID == run.id }),
              !inboundRedrives.contains(where: { $0.value?.originalRun.id == run.id }) else { throw CancellationError() }
        let fence = ChannelInboundAdmission(receipt: admission.receipt, envelope: admission.envelope,
            issuerID: publicationIssuerID, invalidate: invalidate)
        let redrive = ChannelInboundRedrive(originalRun: run, fence: fence)
        inboundAdmissions.append(.init(value: fence))
        inboundRedrives.append(.init(value: redrive))
        return redrive
    }

    public func prepareInboundRedrive(_ redrive: ChannelInboundRedrive, accountID: String,
                                     invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        try validateInboundRedrive(redrive, accountID: accountID)
        let admission = ChannelInboundAdmission(receipt: redrive.originalRun.receipt, envelope: redrive.envelope,
            issuerID: publicationIssuerID, invalidate: invalidate)
        inboundAdmissions.removeAll { $0.value?.isActive != true }
        inboundAdmissions.append(.init(value: admission))
        return admission
    }

    public func claimInboundRedrive(_ redrive: ChannelInboundRedrive, admission: ChannelInboundAdmission,
                                   runID: UUID, at date: Date,
                                   commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() }) throws -> ChannelInboundRun {
        try validateInboundRedrive(redrive, accountID: admission.receipt.accountID)
        try admission.check()
        let original = redrive.originalRun
        guard admission.issuerID == publicationIssuerID, admission.receipt == original.receipt,
              admission.envelope == redrive.envelope, date.timeIntervalSince1970.isFinite,
              let finishedAt = state.inboundRuns?.first(where: { $0.id == original.id })?.finishedAt,
              date >= finishedAt,
              !(state.inboundRuns ?? []).contains(where: { $0.id == runID || $0.messageID == runID }) else { throw CancellationError() }
        let run = ChannelInboundRun(id: runID, receipt: original.receipt, conversationID: original.conversationID,
            messageID: original.messageID, startedAt: date, status: .running)
        try redrive.fence.withCurrent {
            try admission.withCurrent {
                try commit {
                    state.inboundRuns?.append(run)
                    if state.inboundRedrives == nil { state.inboundRedrives = [] }
                    state.inboundRedrives?.append(.init(originalRunID: original.id, redriveRunID: run.id))
                    try persist()
                }
            }
        }
        redrive.close()
        return run
    }

    private func validateInboundRedrive(_ redrive: ChannelInboundRedrive, accountID: String) throws {
        try redrive.check()
        let original = redrive.originalRun
        var cancelled = original
        cancelled.status = .cancelled
        cancelled.finishedAt = state.inboundRuns?.first(where: { $0.id == original.id })?.finishedAt
        guard original.status == .running, redrive.fence.issuerID == publicationIssuerID,
              original.receipt.accountID == accountID, cancelled.finishedAt != nil,
              state.inboundRuns?.contains(cancelled) == true,
              state.inboundReceipts?.contains(original.receipt) == true,
              original.receipt.isConsistent(with: redrive.envelope), inboundReceiptIsCurrent(original.receipt),
              state.inbound.contains(redrive.envelope),
              !(state.inboundRedrives ?? []).contains(where: { $0.originalRunID == original.id || $0.redriveRunID == original.id }) else { throw CancellationError() }
    }

    private static func validateInboundRedrives(_ redrives: [ChannelInboundRedriveRecord], runs: [ChannelInboundRun]) throws {
        let originals = Set(redrives.map(\.originalRunID)), children = Set(redrives.map(\.redriveRunID))
        guard originals.count == redrives.count, children.count == redrives.count,
              originals.isDisjoint(with: children) else { throw ChannelServiceError.invalidEnvelope }
        for record in redrives {
            guard let original = runs.first(where: { $0.id == record.originalRunID }),
                  let child = runs.first(where: { $0.id == record.redriveRunID }), original.status == .cancelled,
                  let finishedAt = original.finishedAt, child.startedAt >= finishedAt,
                  original.receipt == child.receipt, original.conversationID == child.conversationID,
                  original.messageID == child.messageID else { throw ChannelServiceError.invalidEnvelope }
        }
        let groups = Dictionary(grouping: runs, by: { $0.receipt.envelopeID })
        guard runs.count == groups.count + redrives.count,
              Set(groups.values.compactMap { $0.first?.messageID }).count == groups.count else { throw ChannelServiceError.invalidEnvelope }
        for group in groups.values {
            guard group.count == 1 || group.count == 2 && redrives.contains(where: { record in
                group.contains(where: { $0.id == record.originalRunID }) && group.contains(where: { $0.id == record.redriveRunID })
            }) else { throw ChannelServiceError.invalidEnvelope }
        }
    }

    private func pruneInboundRedrives() {
        let retained = Set((state.inboundRuns ?? []).map(\.id))
        state.inboundRedrives?.removeAll { !retained.contains($0.originalRunID) || !retained.contains($0.redriveRunID) }
    }

    private func inboundReceiptIsCurrent(_ receipt: ChannelInboundReceipt) -> Bool {
        guard let connection = state.connections.first(where: { $0.id == receipt.connectionID }),
              connection.enabled, connection.agentID == receipt.agentID,
              connection.authorizationAccountID == receipt.accountID,
              publicationRevision(connectionID: connection.id) == receipt.configurationRevision,
              connectors[connection.connectorID] != nil else { return false }
        return true
    }

    private func retireInboundAdmissions(where predicate: (ChannelInboundAdmission) -> Bool) {
        for entry in inboundAdmissions { if let value = entry.value, predicate(value) { value.close() } }
        inboundAdmissions.removeAll { $0.value?.isActive != true }
    }

    /// Read-only preparation. No connection ID, credential or peer identity is
    /// accepted from model data; one enabled own-account/own-agent route wins.
    public func proposePublication(
        agentID: UUID, accountID: String, outbound: ChannelOutbound, to address: ChannelAddress,
        requiresAttachments: Bool = false
    ) throws -> ChannelPublication {
        let platform = address.platform.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["slack", "discord"].contains(platform), !accountID.isEmpty,
              accountID.utf8.count <= 256,
              !accountID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ChannelPublicationError.invalid
        }
        let matches = state.connections.filter {
            $0.enabled && $0.agentID == agentID && $0.authorizationAccountID == accountID && $0.connectorID == platform
        }
        guard let connection = matches.first, let connector = connectors[platform],
              let connectorRevision = connectorRevisions[platform] else {
            throw ChannelPublicationError.unavailable
        }
        guard matches.count == 1 else { throw ChannelPublicationError.ambiguous }
        // Check the intended capability before a caller requests source access.
        // A text-only initial proposal must not obscure an attachment intent.
        guard !requiresAttachments || connector.descriptor.supportsAttachments else {
            throw ChannelServiceError.unsupportedCapability("attachments")
        }
        let (outbound, address) = try Self.normalize(outbound, to: address, connection: connection)
        try Self.validateCapabilities(outbound, address: address, descriptor: connector.descriptor)
        return .init(agentID: agentID, connection: connection, address: address, outbound: outbound,
            issuerID: publicationIssuerID, configurationRevision: publicationRevision(connectionID: connection.id),
            processRevision: connectionRevisions[connection.id], connectorRevision: connectorRevision,
            connectorDescriptor: connector.descriptor)
    }

    /// The host must first obtain consent covering this entire proposal. This
    /// synchronous critical section revalidates and saves, but never sends.
    @discardableResult
    public func enqueueApprovedPublication(
        _ proposal: ChannelPublication, lifetime: ChannelPublicationLifetime,
        idempotencyKey: UUID, at: Date = Date(), origin: ChannelDeliveryOrigin? = nil
    ) throws -> ChannelDelivery {
        guard origin?.isConsistent(agentID: proposal.agentID, outbound: proposal.outbound) ?? true else {
            throw ChannelPublicationError.invalid
        }
        return try lifetime.commit(proposal, origin: origin, idempotencyKey: idempotencyKey) {
            guard proposal.issuerID == publicationIssuerID,
                  state.connections.first(where: { $0.id == proposal.connectionID }).map(ChannelPublication.configuration) == proposal.connection,
                  proposal.connection.enabled, proposal.connection.agentID == proposal.agentID,
                  connectionRevisions[proposal.connectionID] == proposal.processRevision,
                  publicationRevision(connectionID: proposal.connectionID) == proposal.configurationRevision,
                  connectorRevisions[proposal.address.platform] == proposal.connectorRevision,
                  let connector = connectors[proposal.address.platform],
                  connector.descriptor == proposal.connectorDescriptor else { throw ChannelPublicationError.stale }
            // Keep the revision in the same atomic envelope as the queued row,
            // including the first publication from a legacy configuration.
            let before = state
            do {
                if state.publicationRevisions == nil { state.publicationRevisions = [:] }
                state.publicationRevisions?[proposal.connectionID.uuidString] = proposal.configurationRevision
                let authorization = ChannelDeliveryAuthorization(ownerAccountID: proposal.ownerAccountID,
                    agentID: proposal.agentID, configurationRevision: proposal.configurationRevision)
                return try enqueue(proposal.outbound, to: proposal.address, connectionID: proposal.connectionID,
                    idempotencyKey: idempotencyKey, at: at, authorization: authorization, origin: origin)
            } catch {
                state = before
                throw error
            }
        }
    }

    @discardableResult
    public func enqueue(
        _ outbound: ChannelOutbound,
        to address: ChannelAddress,
        connectionID: UUID,
        idempotencyKey: UUID = UUID(),
        at: Date = Date()
    ) throws -> ChannelDelivery {
        try enqueue(outbound, to: address, connectionID: connectionID, idempotencyKey: idempotencyKey,
            at: at, authorization: nil, origin: nil)
    }

    private func enqueue(
        _ outbound: ChannelOutbound, to address: ChannelAddress, connectionID: UUID,
        idempotencyKey: UUID, at: Date, authorization: ChannelDeliveryAuthorization?, origin: ChannelDeliveryOrigin?
    ) throws -> ChannelDelivery {
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else {
            throw ChannelServiceError.unknownConnection(connectionID)
        }
        let (outbound, address) = try Self.normalize(outbound, to: address, connection: connection)
        if let existing = state.deliveries.first(where: { $0.idempotencyKey == idempotencyKey }) {
            guard existing.connectionID == connectionID, existing.address == address,
                  existing.outbound == outbound, existing.authorization == authorization, existing.origin == origin else {
                throw ChannelPublicationError.idempotencyConflict
            }
            return existing
        }
        let deliveryID = newDeliveryID()
        guard !state.deliveries.contains(where: { $0.id == deliveryID }) else { throw ChannelServiceError.invalidOutbound }
        let delivery = ChannelDelivery(
            id: deliveryID,
            connectionID: connectionID,
            address: address,
            outbound: outbound,
            idempotencyKey: idempotencyKey,
            nextAttemptAt: at,
            createdAt: at, authorization: authorization, origin: origin
        )
        state.deliveries.append(delivery)
        try persist()
        return delivery
    }

    public func flush(now: Date = Date()) async {
        let dueIDs = state.deliveries.filter {
            ($0.status == .queued || $0.status == .retrying) && $0.nextAttemptAt <= now
        }.map(\.id)
        for id in dueIDs { await attempt(id: id, now: now) }
    }

    public func deliveries() -> [ChannelDelivery] { state.deliveries }

    /// Returns the authoritative persisted delivery record for one enqueue.
    /// Callers must not infer delivery merely because `enqueue` succeeded.
    public func delivery(id: UUID) -> ChannelDelivery? {
        state.deliveries.first(where: { $0.id == id })
    }
    public func failureWakes() -> [ChannelFailureWake] { state.failureWakes }
    public func failureFollowUps() -> [ChannelFailureFollowUp] { state.failureFollowUps ?? [] }

    /// Caller additionally fences the current account, canonical unique direct
    /// binding and host run lifetime around this synchronous durable admission.
    public func claimFailureFollowUp(wakeID: UUID, accountID: String, agentID: UUID, conversationID: UUID,
        at: Date = Date(), commit: @Sendable (() throws -> Void) throws -> Void = { try $0() }
    ) throws -> ChannelFailureFollowUp? {
        guard !(state.failureFollowUps ?? []).contains(where: { $0.id == wakeID }) else { return nil }
        guard at.timeIntervalSince1970.isFinite,
              let wake = state.failureWakes.first(where: { $0.id == wakeID }),
              let delivery = state.deliveries.first(where: { $0.id == wake.deliveryID }),
              delivery.connectionID == wake.connectionID, delivery.status == .deadLetter,
              let authorization = delivery.authorization, let origin = delivery.origin,
              origin.route == .directConversation, origin.conversationID == conversationID,
              authorization.ownerAccountID == accountID, authorization.agentID == agentID,
              origin.isConsistent(agentID: agentID, outbound: delivery.outbound),
              !(state.failureFollowUps ?? []).contains(where: { $0.deliveryID == delivery.id }) else {
            throw ChannelServiceError.invalidEnvelope
        }
        let record = ChannelFailureFollowUp(wake: wake, authorization: authorization, origin: origin, at: at)
        try commit {
            if state.failureFollowUps == nil { state.failureFollowUps = [] }
            state.failureFollowUps?.append(record)
            try persist()
        }
        return record
    }

    public func isFailureFollowUpCurrent(_ expected: ChannelFailureFollowUp) -> Bool {
        expected.status == .running && state.failureFollowUps?.contains(expected) == true
            && state.failureWakes.contains(where: {
                $0.id == expected.id && $0.deliveryID == expected.deliveryID && $0.connectionID == expected.connectionID
            }) && state.deliveries.contains(where: { expected.isConsistent(with: $0) })
    }

    /// Finishes only this already admitted run. No new run, publication, or
    /// authority is created, including when the host account has since changed.
    public func finishFailureFollowUp(_ expected: ChannelFailureFollowUp,
        status: ChannelFailureFollowUp.Status, at: Date = Date()
    ) throws {
        guard status != .running, at.timeIntervalSince1970.isFinite,
              isFailureFollowUpCurrent(expected),
              let index = state.failureFollowUps?.firstIndex(where: { $0 == expected }) else { return }
        state.failureFollowUps?[index].status = status
        state.failureFollowUps?[index].finishedAt = max(at, expected.startedAt)
        try persist()
    }

    public func acknowledgeFailureWake(id: UUID, at: Date = Date()) throws {
        guard at.timeIntervalSince1970.isFinite else { throw ChannelServiceError.invalidEnvelope }
        if let index = state.failureFollowUps?.firstIndex(where: { $0.id == id && $0.status == .running }) {
            let startedAt = state.failureFollowUps?[index].startedAt ?? at
            state.failureFollowUps?[index].status = .cancelled
            state.failureFollowUps?[index].finishedAt = max(at, startedAt)
        }
        state.failureWakes.removeAll { $0.id == id }
        try persist()
    }

    private func attempt(id: UUID, now: Date) async {
        guard let index = state.deliveries.firstIndex(where: { $0.id == id }) else { return }
        let delivery = state.deliveries[index]
        // Another flush may have processed this ID while we awaited a previous
        // delivery. Reserve and recheck before any external side effect.
        guard (delivery.status == .queued || delivery.status == .retrying), delivery.nextAttemptAt <= now,
              sendingDeliveryIDs.insert(id).inserted else { return }
        defer { sendingDeliveryIDs.remove(id) }
        guard let connection = state.connections.first(where: { $0.id == delivery.connectionID }), connection.enabled else {
            deadLetter(index: index, error: ChannelServiceError.disabledConnection(delivery.connectionID).localizedDescription,
                reason: .connectionUnavailable, now: now)
            return
        }
        do {
            _ = try Self.normalize(delivery.outbound, to: delivery.address, connection: connection)
            if let authorization = delivery.authorization {
                guard connection.agentID == authorization.agentID,
                      connection.authorizationAccountID == authorization.ownerAccountID,
                      state.publicationRevisions?[connection.id.uuidString] == authorization.configurationRevision else {
                    throw ChannelPublicationError.stale
                }
            }
        } catch {
            deadLetter(index: index, error: error.localizedDescription, reason: .classify(error), now: now)
            return
        }
        guard let connector = connectors[connection.connectorID] else {
            scheduleFailure(index: index, error: ChannelServiceError.unknownConnector(connection.connectorID).localizedDescription,
                reason: .connectorUnavailable, now: now)
            return
        }
        do { try Self.validateCapabilities(delivery.outbound, address: delivery.address, descriptor: connector.descriptor) }
        catch { deadLetter(index: index, error: error.localizedDescription, reason: .classify(error), now: now); return }
        state.deliveries[index].status = .sending
        state.deliveries[index].attemptCount += 1
        do { try persist() } catch { return }
        do {
            try await connector.send(delivery.outbound, to: delivery.address, connection: connection, idempotencyKey: delivery.idempotencyKey)
            guard let liveIndex = state.deliveries.firstIndex(where: { $0.id == id }) else { return }
            state.deliveries[liveIndex].status = .delivered
            state.deliveries[liveIndex].deliveredAt = now
            state.deliveries[liveIndex].lastError = nil
            if let connectionIndex = state.connections.firstIndex(where: { $0.id == delivery.connectionID }) {
                state.connections[connectionIndex].lastActivityAt = now
            }
            try? persist()
        } catch {
            guard let liveIndex = state.deliveries.firstIndex(where: { $0.id == id }) else { return }
            if case ChannelServiceError.authExpired = error {
                deadLetter(index: liveIndex, error: error.localizedDescription, reason: .classify(error), now: now)
            } else {
                scheduleFailure(index: liveIndex, error: error.localizedDescription, reason: .classify(error), now: now)
            }
        }
    }

    private func scheduleFailure(index: Int, error: String, reason: ChannelFailureReason, now: Date) {
        state.deliveries[index].lastError = error
        if state.deliveries[index].attemptCount >= Self.maximumAttempts {
            deadLetter(index: index, error: error, reason: reason, now: now)
        } else {
            state.deliveries[index].status = .retrying
            let delay = pow(2.0, Double(max(0, state.deliveries[index].attemptCount - 1)))
            state.deliveries[index].nextAttemptAt = now.addingTimeInterval(delay)
            try? persist()
        }
    }

    private func deadLetter(index: Int, error: String, reason: ChannelFailureReason, now: Date) {
        state.deliveries[index].status = .deadLetter
        state.deliveries[index].lastError = error
        let delivery = state.deliveries[index]
        if !state.failureWakes.contains(where: { $0.deliveryID == delivery.id }) {
            state.failureWakes.append(.init(connectionID: delivery.connectionID, deliveryID: delivery.id,
                error: error, createdAt: now, reason: reason))
        }
        try? persist()
    }

    private func ingestFromListener(_ envelope: ChannelEnvelope, connectionID: UUID, token: UUID) -> Bool {
        guard !Task.isCancelled, listeners[connectionID]?.token == token,
              envelope.connectionID == connectionID,
              let connection = state.connections.first(where: { $0.id == connectionID }), connection.enabled,
              envelope.address.platform == connection.connectorID else { return false }
        return (try? ingest(envelope)) == true
    }

    private func recordListenerFailure(connectionID: UUID, token: UUID, error: Error) {
        guard !Task.isCancelled, listeners[connectionID]?.token == token,
              state.connections.contains(where: { $0.id == connectionID && $0.enabled }) else { return }
        let deliveryID = UUID()
        state.failureWakes.append(.init(connectionID: connectionID, deliveryID: deliveryID, error: error.localizedDescription))
        try? persist()
    }

    private func listenerFinished(connectionID: UUID, token: UUID) {
        if listeners[connectionID]?.token == token { listeners[connectionID] = nil }
    }

    private func persist() throws {
        do {
            try Self.save(state, to: storeURL)
            persistedState = state
            storageRevision = UUID()
        } catch {
            state = persistedState
            throw error
        }
    }

    private func publicationRevision(connectionID: UUID) -> UUID {
        state.publicationRevisions?[connectionID.uuidString] ?? publicationIssuerID
    }
    private func advancePublicationRevision(connectionID: UUID) {
        retireInboundAdmissions { $0.receipt.connectionID == connectionID }
        if state.publicationRevisions == nil { state.publicationRevisions = [:] }
        state.publicationRevisions?[connectionID.uuidString] = UUID()
    }
    private static func validateCapabilities(
        _ outbound: ChannelOutbound, address: ChannelAddress, descriptor: ChannelConnectorDescriptor
    ) throws {
        guard descriptor.id == address.platform,
              descriptor.supportsAttachments || outbound.attachments.isEmpty,
              descriptor.supportsThreads || address.threadID == nil else {
            throw ChannelServiceError.unsupportedCapability("this publication")
        }
    }
    private static func normalize(
        _ outbound: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection
    ) throws -> (ChannelOutbound, ChannelAddress) {
        let text = outbound.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let platform = address.platform.trimmingCharacters(in: .whitespacesAndNewlines)
        let channel = address.channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let thread = address.threadID?.trimmingCharacters(in: .whitespacesAndNewlines)
        func validIdentifier(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 512
                && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        }
        guard (!text.isEmpty || !outbound.attachments.isEmpty), text.count <= maximumMessageCharacters,
              platform == connection.connectorID, ChannelCompatibility.safePlatformIdentifier(platform) == platform,
              validIdentifier(channel), thread.map(validIdentifier) != false,
              outbound.attachments.count <= maximumAttachmentCount else { throw ChannelServiceError.invalidOutbound }
        var total: Int64 = 0
        for attachment in outbound.attachments {
            try ChannelAttachmentPolicy.validate(filename: attachment.filename, mimeType: attachment.mimeType, count: attachment.byteCount)
            guard attachment.blobID.utf8.count == 64,
                  attachment.blobID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw RESTChannelConnectorError.attachmentIntegrity
            }
            total += attachment.byteCount // Per-item/count bounds exclude overflow.
        }
        guard total <= maximumTotalAttachmentBytes else { throw ChannelServiceError.invalidOutbound }
        return (.init(text: text, attachments: outbound.attachments),
                .init(platform: platform, channelID: channel, threadID: thread))
    }

    private static func save(_ state: ChannelPersistentState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(state).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
