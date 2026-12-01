import Foundation
import Dispatch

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
    func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws
    func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws
}

/// A connector that waits for each host admission before reading ahead.
public protocol ChannelBackpressuredConnector: ChannelConnector {
    func consumeInbound(connection: ChannelConnection,
                        receive: @escaping @Sendable (ChannelEnvelope) async throws -> Void) async throws
}

public extension ChannelConnector {
    func profile(connection: ChannelConnection) async throws -> ChannelProfile? { nil }
    func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        throw ChannelServiceError.unsupportedCapability("reactions")
    }
    func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        throw ChannelServiceError.unsupportedCapability("reactions")
    }
}

private struct PendingChannelConnectionCreation: Codable, Sendable {
    let ownerID: UUID
    let connection: ChannelConnection
}

fileprivate struct PendingChannelAutomationEvent: Codable, Hashable, Sendable {
    let envelopeID: String
    let connectionID: UUID
    let accountID: String
    let configurationRevision: UUID
    let credentialRevision: UUID?
}

private final class ChannelInboundRetryState: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    private var reported = false
    func madeProgress() { lock.withLock { attempts = 0; reported = false } }
    func shouldReport() -> Bool { lock.withLock { if reported { return false }; reported = true; return true } }
    func nextAttempt() -> Int { lock.withLock { attempts = min(attempts + 1, 64); return attempts } }
}

/// A persisted authenticated channel event awaiting delivery to the host's
/// automation and workflow journals. It is not an execution grant.
public struct ChannelAutomationHandoff: Sendable {
    public let envelope: ChannelEnvelope
    public var accountID: String { receipt.accountID }
    fileprivate let receipt: PendingChannelAutomationEvent
    fileprivate let storeURL: URL

    /// Serialize the final downstream admission against connection edits in
    /// every process using the same channel store.
    public func commit(_ operation: () throws -> Void) throws {
        try ChannelService.commitAutomationHandoff(self, operation)
    }

    public func automationPayloadJSON() throws -> Data { try Self.payloadJSON(envelope) }

    fileprivate static func payloadJSON(_ envelope: ChannelEnvelope) throws -> Data {
        let payload: [String: Any] = ["channel": envelope.address.channelID, "sender": envelope.senderID,
            "text": envelope.text, "platform": envelope.address.platform, "authenticated": true]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard data.count <= 10_485_760 else { throw ChannelServiceError.invalidEnvelope }
        return data
    }
}

public enum ChannelAutomationHandoffAvailability: String, Sendable {
    case waiting, sourceChanged
}

/// A reviewable snapshot. A discard succeeds only if the same set is still
/// present under the same account and availability at the final commit.
public struct ChannelAutomationHandoffGroup: Identifiable, Sendable {
    public let accountID: String
    public let connectionID: UUID
    public let connectionName: String
    public let availability: ChannelAutomationHandoffAvailability
    public var count: Int { receipts.count }
    public var id: String { "\(accountID.utf8.count):\(accountID):\(connectionID.uuidString):\(availability.rawValue)" }
    fileprivate let receipts: Set<PendingChannelAutomationEvent>
    fileprivate let storeURL: URL
}

/// Holds a kernel lease while a host creates a Keychain item and publishes its connection.
public final class ChannelConnectionCreationLease: @unchecked Sendable {
    fileprivate let process: ChannelProcessLease
    fileprivate let connection: ChannelConnection
    fileprivate let storeURL: URL

    fileprivate init(process: ChannelProcessLease, connection: ChannelConnection, storeURL: URL) {
        self.process = process; self.connection = connection; self.storeURL = storeURL.standardizedFileURL
    }
}

private struct ChannelPersistentState: Codable, Sendable {
    var schemaVersion = 1
    var storeRevision: UUID? = nil
    var connections: [ChannelConnection] = []
    var inbound: [ChannelEnvelope] = []
    var deliveries: [ChannelDelivery] = []
    var failureWakes: [ChannelFailureWake] = []
    // Absent in legacy files. Versions are persisted with configuration writes
    // so restored publications cannot follow a replacement connection (or ABA).
    var publicationRevisions: [String: UUID]? = nil
    // Credential rotation invalidates sends and live admissions without
    // invalidating completed inbound cards' original source receipts.
    var credentialRevisions: [String: UUID]? = nil
    var failureFollowUps: [ChannelFailureFollowUp]? = nil
    var inboundReceipts: [ChannelInboundReceipt]? = nil
    var inboundRuns: [ChannelInboundRun]? = nil
    var inboundRedrives: [ChannelInboundRedriveRecord]? = nil
    var inboundCredentialRevisions: [String: UUID]? = nil
    var pendingAutomationEvents: [PendingChannelAutomationEvent]? = nil
    // References retired by a human deletion cannot be reused: another process
    // may still be completing the corresponding Keychain cleanup.
    var retiredCredentialReferences: [String]? = nil
    var pendingCredentialCleanup: [String]? = nil
    var pendingConnectionCreations: [String: PendingChannelConnectionCreation]? = nil
    // Only running/sending rows have an owner. Legacy rows omit this map.
    var activityOwners: [String: UUID]? = nil
}

public struct ChannelServiceSnapshot: Sendable {
    public let connections: [ChannelConnection]
    public let inbound: [ChannelEnvelope]
    public let deliveries: [ChannelDelivery]
    public let failureWakes: [ChannelFailureWake]
    public let failureFollowUps: [ChannelFailureFollowUp]
}

public actor ChannelService {
    public static let maximumMessageCharacters = 8_000
    public static let maximumAttempts = 3
    public static let maximumRetainedInboundEvents = 10_000
    public static let maximumAttachmentCount = 64
    public static let maximumTotalAttachmentBytes: Int64 = 100 * 1_024 * 1_024

    // Store locks and credential fences are synchronous and can wait on
    // other processes. Keep that work off Swift's cooperative executor.
    private nonisolated let storeExecutor = DispatchSerialQueue(label: "Filicon.ChannelService")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { storeExecutor.asUnownedSerialExecutor() }

    private let storeURL: URL
    private let newDeliveryID: @Sendable () -> UUID
    private let afterStoreWrite: @Sendable () throws -> Void
    private let inboundRetryDelay: @Sendable (Int) async throws -> Void
    private let activityLease: ChannelProcessLease
    private var state: ChannelPersistentState
    private var persistedState: ChannelPersistentState
    private var persistedBytes: Data?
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
    private var sendingDeliveryIDs: Set<UUID> = []
    private enum DeliveryOutcome {
        case delivered(Date)
        case failed(String, ChannelFailureReason, Date, permanent: Bool)
    }
    private var pendingDeliveryOutcomes: [UUID: DeliveryOutcome] = [:]
    // Approval snapshots cover counts as well as configuration, including ABA edits.
    private var storageRevision = UUID()
    private let publicationIssuerID = UUID()
    private var inboundAdmissions: [WeakChannelInboundAdmission] = []
    private var inboundRedrives: [WeakChannelInboundRedrive] = []

    public init(storeURL: URL, newDeliveryID: @escaping @Sendable () -> UUID = { UUID() },
                now: @Sendable () -> Date = { Date() },
                afterStoreWrite: @escaping @Sendable () throws -> Void = {},
                inboundRetryDelay: @escaping @Sendable (Int) async throws -> Void = { attempt in
                    try await Task.sleep(for: .seconds(min(60, 1 << min(max(0, attempt - 1), 6))))
                }) throws {
        self.storeURL = storeURL
        self.newDeliveryID = newDeliveryID
        self.afterStoreWrite = afterStoreWrite
        self.inboundRetryDelay = inboundRetryDelay
        self.activityLease = try ChannelProcessLease(store: storeURL)
        let loaded: (ChannelPersistentState, Data?) = try ChannelStoreLock.withLock(storeURL) {
            guard let bytes = try ChannelStoreLock.read(storeURL) else { return (.init(), nil) }
            var loaded = try Self.decodeState(bytes)
            if try Self.recoverAbandoned(in: &loaded, storeURL: storeURL, now: now()) {
                loaded.storeRevision = UUID()
                let recovered = try Self.encode(loaded)
                try Self.write(recovered, to: storeURL)
                return (loaded, recovered)
            }
            return (loaded, bytes)
        }
        state = loaded.0; persistedState = loaded.0; persistedBytes = loaded.1
    }

    private static func decodeState(_ data: Data) throws -> ChannelPersistentState {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["storeRevision"] {
                guard let value = raw as? String, UUID(uuidString: value) != nil else { throw ChannelServiceError.invalidEnvelope }
            }
            if let raw = root["activityOwners"], !(raw is [String: Any]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["credentialRevisions"], !(raw is [String: Any]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["inboundCredentialRevisions"], !(raw is [String: Any]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["retiredCredentialReferences"], !(raw is [String]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["pendingCredentialCleanup"], !(raw is [String]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["pendingConnectionCreations"], !(raw is [String: Any]) { throw ChannelServiceError.invalidEnvelope }
            if let raw = root["pendingAutomationEvents"], !(raw is [Any]) { throw ChannelServiceError.invalidEnvelope }
            guard let rawConnections = root["connections"] as? [[String: Any]],
                  rawConnections.allSatisfy({ value in
                      guard let cursors = value["channelCursors"] else { return true }
                      return cursors is [String: String]
                  }) else { throw ChannelServiceError.invalidEnvelope }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            let state = try decoder.decode(ChannelPersistentState.self, from: data)
            guard state.connections.allSatisfy(Self.validChannelCursors) else { throw ChannelServiceError.invalidEnvelope }
            let retired = state.retiredCredentialReferences ?? [], pending = state.pendingCredentialCleanup ?? []
            guard Set(retired).count == retired.count, Set(pending).count == pending.count,
                  Set(pending).isSubset(of: Set(retired)),
                  retired.allSatisfy({ $0.hasPrefix("keychain://channels/") && $0.count > "keychain://channels/".count }),
                  Set(retired).isDisjoint(with: Set(state.connections.flatMap { credentialKeys($0) })) else {
                throw ChannelServiceError.invalidEnvelope
            }
            let creations = state.pendingConnectionCreations ?? [:]
            var reservedKeys = Set(state.connections.flatMap { credentialKeys($0) })
            var reservedIDs = Set(state.connections.map(\.id))
            guard creations.count <= 500 else { throw ChannelServiceError.invalidEnvelope }
            for (key, creation) in creations {
                let connection = creation.connection, keys = credentialKeys(connection)
                guard key == creation.ownerID.uuidString,
                      ChannelCompatibility.safePlatformIdentifier(connection.connectorID) != nil,
                      connection.secretReference.hasPrefix("keychain://channels/"),
                      connection.secretReference.count > "keychain://channels/".count,
                      reservedIDs.insert(connection.id).inserted,
                      keys.isDisjoint(with: reservedKeys), keys.isDisjoint(with: Set(retired)) else {
                    throw ChannelServiceError.invalidEnvelope
                }
                reservedKeys.formUnion(keys)
            }
            guard Set((state.credentialRevisions ?? [:]).keys).isSubset(of: Set(state.connections.map { $0.id.uuidString })) else {
                throw ChannelServiceError.invalidEnvelope
            }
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
            let receipts = state.inboundReceipts ?? []
            let acceptedEnvelopes = state.inbound
            let envelopesByID = Dictionary(grouping: acceptedEnvelopes, by: \.id)
            let handoffs = state.pendingAutomationEvents ?? []
            guard handoffs.count <= Self.maximumRetainedInboundEvents,
                  Set(handoffs.map(\.envelopeID)).count == handoffs.count,
                  handoffs.allSatisfy({ item in
                      !item.accountID.isEmpty && item.accountID.utf8.count <= 256
                          && !item.accountID.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
                          && envelopesByID[item.envelopeID]?.count == 1
                          && envelopesByID[item.envelopeID]?.first?.connectionID == item.connectionID
                  }) else { throw ChannelServiceError.invalidEnvelope }
            guard receipts.count <= state.inbound.count,
                  Set(receipts.map(\.envelopeID)).count == receipts.count,
                  receipts.allSatisfy({ receipt in
                      let matches = envelopesByID[receipt.envelopeID] ?? []
                      return matches.count == 1 && matches.first.map(receipt.isConsistent(with:)) == true
                  }) else { throw ChannelServiceError.invalidEnvelope }
            if let values = state.inboundRuns {
                let redrives = state.inboundRedrives ?? []
                guard values.count <= receipts.count + redrives.count,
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
                }
            } else if state.inboundRedrives?.isEmpty == false {
                throw ChannelServiceError.invalidEnvelope
            }
            let permitted = Set(state.deliveries.filter { $0.status == .sending }.map { activityKey("delivery", $0.id) })
                .union((state.inboundRuns ?? []).filter { $0.status == .running }.map { activityKey("inbound", $0.id) })
                .union((state.failureFollowUps ?? []).filter { $0.status == .running }.map { activityKey("followup", $0.id) })
            guard Set((state.activityOwners ?? [:]).keys).isSubset(of: permitted) else { throw ChannelServiceError.invalidEnvelope }
            let liveInbound = Set((state.inboundRuns ?? []).filter { $0.status == .running }.map { $0.id.uuidString })
            guard Set((state.inboundCredentialRevisions ?? [:]).keys).isSubset(of: liveInbound) else { throw ChannelServiceError.invalidEnvelope }
            return state
    }

    private static func activityKey(_ kind: String, _ id: UUID) -> String { "\(kind):\(id.uuidString)" }

    private static func sameInboundIdentity(_ lhs: ChannelInboundRun, _ rhs: ChannelInboundRun) -> Bool {
        lhs.id == rhs.id && lhs.receipt == rhs.receipt && lhs.conversationID == rhs.conversationID
            && lhs.messageID == rhs.messageID && abs(lhs.startedAt.timeIntervalSince(rhs.startedAt)) < 0.001
    }

    private static func validChannelCursors(_ connection: ChannelConnection) -> Bool {
        guard let cursors = connection.channelCursors else { return true }
        return cursors.count <= Self.maximumRetainedInboundEvents && cursors.allSatisfy { channel, cursor in
            validChannelID(channel) && ChannelCursorValidation.isValid(cursor, platform: connection.connectorID)
        }
    }

    private static func validChannelID(_ channel: String) -> Bool {
        !channel.isEmpty && channel.utf8.count <= 512
            && !channel.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func sameEnvelope(_ lhs: ChannelEnvelope, _ rhs: ChannelEnvelope) -> Bool {
        lhs.connectionID == rhs.connectionID && lhs.externalEventID == rhs.externalEventID && lhs.address == rhs.address
            && lhs.senderID == rhs.senderID && lhs.senderDisplayName == rhs.senderDisplayName && lhs.text == rhs.text
            && lhs.cursor == rhs.cursor && lhs.attachments == rhs.attachments && lhs.reactions == rhs.reactions
            && lhs.channelScopedIdentity == rhs.channelScopedIdentity
            && abs(lhs.timestamp.timeIntervalSince(rhs.timestamp)) < 0.001
    }

    private static func sameFollowUpIdentity(_ lhs: ChannelFailureFollowUp, _ rhs: ChannelFailureFollowUp) -> Bool {
        lhs.id == rhs.id && lhs.deliveryID == rhs.deliveryID && lhs.connectionID == rhs.connectionID
            && lhs.accountID == rhs.accountID && lhs.agentID == rhs.agentID && lhs.conversationID == rhs.conversationID
            && abs(lhs.startedAt.timeIntervalSince(rhs.startedAt)) < 0.001
    }

    private static func recoverAbandoned(in state: inout ChannelPersistentState, storeURL: URL, now: Date) throws -> Bool {
        guard now.timeIntervalSince1970.isFinite else { throw ChannelServiceError.invalidEnvelope }
        var changed = false
        for (key, creation) in state.pendingConnectionCreations ?? [:] {
            guard try !ChannelProcessLease.isLive(creation.ownerID, store: storeURL) else { continue }
            state.pendingConnectionCreations?.removeValue(forKey: key)
            let orphaned = credentialKeys(creation.connection)
            state.retiredCredentialReferences = Set((state.retiredCredentialReferences ?? []) + Array(orphaned)).sorted()
            state.pendingCredentialCleanup = Set((state.pendingCredentialCleanup ?? []) + Array(orphaned)).sorted()
            changed = true
        }
        let owners = state.activityOwners ?? [:]
        func abandoned(_ key: String) throws -> Bool {
            guard let owner = owners[key] else { return true }
            return try !ChannelProcessLease.isLive(owner, store: storeURL)
        }
        if var values = state.failureFollowUps {
            for index in values.indices where values[index].status == .running {
                let key = activityKey("followup", values[index].id)
                if try abandoned(key) {
                    values[index].status = .interrupted; values[index].finishedAt = max(now, values[index].startedAt)
                    state.activityOwners?.removeValue(forKey: key); changed = true
                }
            }
            state.failureFollowUps = values
        }
        if var values = state.inboundRuns {
            for index in values.indices where values[index].status == .running {
                let key = activityKey("inbound", values[index].id)
                if try abandoned(key) {
                    values[index].status = .interrupted; values[index].finishedAt = max(now, values[index].startedAt)
                    state.activityOwners?.removeValue(forKey: key); changed = true
                    state.inboundCredentialRevisions?.removeValue(forKey: values[index].id.uuidString)
                }
            }
            state.inboundRuns = values
        }
        for index in state.deliveries.indices where state.deliveries[index].status == .sending {
            let key = activityKey("delivery", state.deliveries[index].id)
            if try abandoned(key) {
                state.deliveries[index].status = .retrying
                state.activityOwners?.removeValue(forKey: key); changed = true
            }
        }
        return changed
    }

    deinit { for listener in listeners.values { listener.task.cancel() } }

    public func register(_ connector: any ChannelConnector) {
        #if FILICON_LIMITED_BETA
        return
        #else
        retireInboundAdmissions { $0.envelope.address.platform == connector.descriptor.id }
        connectors[connector.descriptor.id] = connector
        connectorRevisions[connector.descriptor.id] = UUID()
        #endif
    }

    public func connectorDescriptors() -> [ChannelConnectorDescriptor] {
        connectors.values.map(\.descriptor).sorted { $0.displayName < $1.displayName }
    }

    private static func credentialKeys(_ connection: ChannelConnection) -> Set<String> {
        var keys: Set<String> = [connection.secretReference]
        if connection.authKind == .oauth { keys.insert(connection.secretReference + ".refresh") }
        return keys
    }

    @discardableResult
    public func saveConnection(_ connection: ChannelConnection) throws -> ChannelConnection {
        guard let connectorID = ChannelCompatibility.safePlatformIdentifier(connection.connectorID),
              Self.validChannelCursors(connection),
              connection.secretReference.hasPrefix("keychain://channels/"),
              connection.secretReference.count > "keychain://channels/".count,
              Self.credentialKeys(connection).isDisjoint(with: Set(state.retiredCredentialReferences ?? [])),
              !(state.pendingConnectionCreations ?? [:]).values.contains(where: {
                  $0.connection.id == connection.id || !Self.credentialKeys($0.connection).isDisjoint(with: Self.credentialKeys(connection))
              }) else {
            throw ChannelServiceError.invalidConnection
        }
        var connection = connection
        connection.displayName = ChannelCompatibility.normalizedLabel(connection.displayName, platform: connectorID)
        if let index = state.connections.firstIndex(where: { $0.id == connection.id }) {
            let previous = state.connections[index]
            let sameSource = previous.connectorID == connection.connectorID
                && previous.authorizationAccountID == connection.authorizationAccountID
                && previous.accountID == connection.accountID && previous.secretReference == connection.secretReference
                && previous.authKind == connection.authKind
            if sameSource {
                connection.cursor = previous.cursor
                connection.channelCursors = previous.channelCursors
                connection.lastActivityAt = previous.lastActivityAt
                if previous.channelCursors == nil, previous.accountLabel != connection.accountLabel,
                   ["slack", "discord"].contains(connection.connectorID) {
                    var migrated: [String: String] = [:]
                    if let cursor = previous.cursor {
                        guard ChannelCursorValidation.isValid(cursor, platform: previous.connectorID) else { throw ChannelServiceError.invalidConnection }
                        for channel in SlackChannelConnector.channelIDs(previous.accountLabel) { migrated[channel] = cursor }
                    }
                    connection.channelCursors = migrated
                }
            } else {
                connection.cursor = nil; connection.channelCursors = nil; connection.lastActivityAt = nil
            }
            guard Self.validChannelCursors(connection) else { throw ChannelServiceError.invalidConnection }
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

    /// Persist creation intent before the host writes either Keychain item.
    /// The returned lease keeps other instances from recovering a live attempt.
    public func beginConnectionCreation(_ proposed: ChannelConnection) throws -> ChannelConnectionCreationLease {
        try Task.checkCancellation()
        guard let connectorID = ChannelCompatibility.safePlatformIdentifier(proposed.connectorID),
              proposed.secretReference.hasPrefix("keychain://channels/"),
              proposed.secretReference.count > "keychain://channels/".count,
              proposed.cursor == nil, proposed.channelCursors == nil, proposed.lastActivityAt == nil else { throw ChannelServiceError.invalidConnection }
        var connection = proposed
        connection.displayName = ChannelCompatibility.normalizedLabel(connection.displayName, platform: connectorID)
        let process = try ChannelProcessLease(store: storeURL)
        let lease = ChannelConnectionCreationLease(process: process, connection: connection, storeURL: storeURL)
        try refreshFromStore()
        let keys = Self.credentialKeys(connection)
        guard keys.isDisjoint(with: Set(state.retiredCredentialReferences ?? [])),
              !state.connections.contains(where: { $0.id == connection.id || !Self.credentialKeys($0).isDisjoint(with: keys) }),
              !(state.pendingConnectionCreations ?? [:]).values.contains(where: {
                  $0.connection.id == connection.id || !Self.credentialKeys($0.connection).isDisjoint(with: keys)
              }), (state.pendingConnectionCreations ?? [:]).count < 500 else { throw ChannelServiceError.invalidConnection }
        if state.pendingConnectionCreations == nil { state.pendingConnectionCreations = [:] }
        state.pendingConnectionCreations?[process.id.uuidString] = .init(ownerID: process.id, connection: connection)
        try persist(checkCancellation: true)
        return lease
    }

    @discardableResult
    public func publishCreatedConnection(
        _ lease: ChannelConnectionCreationLease,
        commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() }
    ) throws -> ChannelConnection {
        try Task.checkCancellation()
        guard lease.storeURL == storeURL.standardizedFileURL else { throw ChannelServiceError.invalidConnection }
        var published: ChannelConnection?
        try commit {
            guard published == nil else { throw CancellationError() }
            try Task.checkCancellation()
            try refreshFromStore()
            let key = lease.process.id.uuidString
            guard let pending = state.pendingConnectionCreations?[key], pending.ownerID == lease.process.id,
                  pending.connection == lease.connection else { throw ChannelServiceError.concurrentUpdate }
            state.pendingConnectionCreations?.removeValue(forKey: key)
            state.connections.append(pending.connection)
            advancePublicationRevision(connectionID: pending.connection.id)
            try persist(checkCancellation: true)
            published = pending.connection
        }
        guard let published else { throw CancellationError() }
        connectionRevisions[published.id] = UUID()
        // Closing admissions can re-enter a host scope, so do it after its fence is released.
        stop(connectionID: published.id)
        return published
    }

    /// If publication already committed, leave the live connection and its key intact.
    public func cancelConnectionCreation(_ lease: ChannelConnectionCreationLease) throws {
        guard lease.storeURL == storeURL.standardizedFileURL else { throw ChannelServiceError.invalidConnection }
        try refreshFromStore()
        let key = lease.process.id.uuidString
        guard let pending = state.pendingConnectionCreations?[key] else { return }
        guard pending.ownerID == lease.process.id, pending.connection == lease.connection else { throw ChannelServiceError.concurrentUpdate }
        state.pendingConnectionCreations?.removeValue(forKey: key)
        let orphaned = Self.credentialKeys(pending.connection)
        state.retiredCredentialReferences = Set((state.retiredCredentialReferences ?? []) + Array(orphaned)).sorted()
        state.pendingCredentialCleanup = Set((state.pendingCredentialCleanup ?? []) + Array(orphaned)).sorted()
        try persist()
    }

    public func connections() -> [ChannelConnection] {
        try? refreshFromStore()
        return state.connections.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// A coherent, validated snapshot for host projections and admission.
    public func verifiedSnapshot() throws -> ChannelServiceSnapshot {
        try refreshFromStore()
        return .init(connections: state.connections.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending },
            inbound: state.inbound, deliveries: state.deliveries, failureWakes: state.failureWakes,
            failureFollowUps: state.failureFollowUps ?? [])
    }

    public func verifyOwnCredential(agentID: UUID, accountID: String, platform: String) async throws -> String {
        try refreshFromStore()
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
        try refreshFromStore()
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

    public func resolveSlackConversation(named name: String, connectionID: UUID, accountID: String, agentID: UUID) async throws -> String {
        try refreshFromStore()
        guard let connection = state.connections.first(where: { $0.id == connectionID }),
              connection.connectorID == "slack", connection.enabled,
              connection.authorizationAccountID == accountID, connection.agentID == nil || connection.agentID == agentID,
              let connector = connectors["slack"] as? SlackChannelConnector else {
            throw SlackConversationLookupError.unavailable
        }
        let revision = connectionRevisions[connectionID]
        let configurationRevision = publicationRevision(connectionID: connectionID)
        let connectorRevision = connectorRevisions["slack"]
        let result: Result<String, Error>
        do { result = .success(try await connector.conversationID(named: name, connection: connection)) }
        catch { result = .failure(error) }
        try Task.checkCancellation()
        try refreshFromStore()
        guard connectionRevisions[connectionID] == revision,
              publicationRevision(connectionID: connectionID) == configurationRevision,
              connectorRevisions["slack"] == connectorRevision else {
            throw SlackConversationLookupError.workspaceChanged
        }
        return try result.get()
    }

    /// Read-only inspection; credential writes must use commitCredential so
    /// the host fence and channel store lock cover the actual write.
    public func withCredentialSnapshot<Result: Sendable>(
        _ operation: @Sendable ([ChannelConnection]) throws -> Result
    ) throws -> Result {
        try refreshFromStore()
        return try operation(state.connections)
    }

    public func commitCredential<Result: Sendable>(
        connectionID: UUID,
        commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() },
        _ operation: @escaping @Sendable ([ChannelConnection]) throws -> (result: Result, changed: Bool)
    ) throws -> Result {
        let expected = persistedBytes
        try refreshFromStore()
        guard expected == persistedBytes else { throw ChannelServiceError.concurrentUpdate }
        // Invalidate scoped pending delivery authority durably BEFORE a token
        // can change. A failed/no-op credential attempt conservatively retires
        // that authority too. Persistence failure prevents the credential write.
        // Legacy human queue entries keep their existing configuration policy.
        let affected: Set<UUID>
        if let target = state.connections.first(where: { $0.id == connectionID }) {
            // The secure-input writer changes the target's base reference.
            // Other connections may use that same key directly or as an OAuth
            // refresh key; their existing work must be fenced as well.
            affected = Set(state.connections.filter { connection in
                connection.secretReference == target.secretReference
                    || (connection.authKind == .oauth && connection.secretReference + ".refresh" == target.secretReference)
            }.map(\.id))
            if state.credentialRevisions == nil { state.credentialRevisions = [:] }
            for id in affected { state.credentialRevisions?[id.uuidString] = UUID() }
            try persist()
        } else { affected = [connectionID] }
        // Even without a queued row, a throwing/no-op credential writer can
        // retire a suspended proposal or profile request. This local fence is
        // advanced before entering the writer, not only on its success path.
        for id in affected { connectionRevisions[id] = UUID() }
        retireInboundAdmissions { affected.contains($0.receipt.connectionID) }
        var outcome: (result: Result, changed: Bool)?
        var latest: (ChannelPersistentState, Data?)?
        do {
            // The host's scope lock is acquired before the channel store lock.
            // Recheck while holding both, then perform the synchronous write.
            try commit {
                guard outcome == nil else { throw CancellationError() }
                try ChannelStoreLock.withLock(storeURL) {
                    let current = try ChannelStoreLock.read(storeURL)
                    guard current == persistedBytes else {
                        latest = (try current.map(Self.decodeState) ?? .init(), current)
                        throw ChannelServiceError.concurrentUpdate
                    }
                    outcome = try operation(state.connections)
                }
            }
        } catch {
            if let latest { adoptExternalState(latest) }
            throw error
        }
        guard let outcome else { throw CancellationError() }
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
        try refreshFromStore()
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
            _ = try removeConnectionPersisted(id: change.connectionID)
        }
        // Closing an inbound admission can invalidate the same execution scope
        // that fenced the save. Do that only after the fence is released.
        stop(connectionID: change.connectionID)
    }

    @discardableResult
    public func refreshProfile(connectionID: UUID) async throws -> ChannelProfile? {
        try refreshFromStore()
        guard let connection = state.connections.first(where: { $0.id == connectionID }) else { throw ChannelServiceError.unknownConnection(connectionID) }
        guard let connector = connectors[connection.connectorID] else { throw ChannelServiceError.unknownConnector(connection.connectorID) }
        let revision = connectionRevisions[connectionID]
        let request = UUID()
        profileRequests[connectionID] = request
        defer { if profileRequests[connectionID] == request { profileRequests[connectionID] = nil } }
        let value = try await connector.profile(connection: connection)
        try Task.checkCancellation()
        try refreshFromStore()
        guard let index = state.connections.firstIndex(where: { $0.id == connectionID }) else {
            throw ChannelServiceError.unknownConnection(connectionID)
        }
        guard connectionRevisions[connectionID] == revision, profileRequests[connectionID] == request else {
            throw CancellationError()
        }
        // Merge only the remote profile; retain cursor/activity updates accepted
        // while the remote call was in flight. Never retain an index across await.
        state.connections[index].profile = value
        state.connections[index].accountID = value?.workspaceID ?? value?.id
        advancePublicationRevision(connectionID: connectionID)
        try persist()
        retireInboundAdmissions { $0.receipt.connectionID == connectionID }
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
        state.connections[index].enabled = enabled
        advancePublicationRevision(connectionID: id)
        try persist()
        connectionRevisions[id] = UUID()
        if !enabled { stop(connectionID: id) }
        else { retireInboundAdmissions { $0.receipt.connectionID == id } }
    }

    @discardableResult
    public func removeConnection(id: UUID) throws -> ChannelConnection {
        let value = try removeConnectionPersisted(id: id)
        stop(connectionID: id)
        return value
    }

    /// Retire unshared keys in the same durable transaction as the removal.
    /// The host can retry Keychain deletion after a crash without racing reuse.
    public func removeConnectionAndRetireCredentials(id: UUID) throws {
        _ = try removeConnectionPersisted(id: id, retireCredentials: true)
        stop(connectionID: id)
    }

    public func pendingCredentialCleanup() throws -> [String] {
        try recoverAbandonedActivities(now: .now)
        return (state.pendingCredentialCleanup ?? []).sorted()
    }

    /// Failed creation may have committed even when its caller saw an error.
    /// Only references absent from a fresh durable snapshot can be retired;
    /// persistence and the tombstone prevent a concurrent connection reusing
    /// them before the host finishes deleting the associated Keychain items.
    public func retireUnreferencedCredentials(_ references: [String]) throws {
        let keys = Set(references)
        guard keys.allSatisfy({ $0.hasPrefix("keychain://channels/") && $0.count > "keychain://channels/".count }) else {
            throw ChannelServiceError.invalidConnection
        }
        for _ in 0..<3 {
            try refreshFromStore()
            let liveKeys = Set(state.connections.flatMap { Self.credentialKeys($0) })
                .union((state.pendingConnectionCreations ?? [:]).values.flatMap { Self.credentialKeys($0.connection) })
            let orphaned = keys.subtracting(liveKeys)
            guard !orphaned.isEmpty else { return }
            state.retiredCredentialReferences = Set((state.retiredCredentialReferences ?? []) + Array(orphaned)).sorted()
            state.pendingCredentialCleanup = Set((state.pendingCredentialCleanup ?? []) + Array(orphaned)).sorted()
            do { try persist(); return }
            catch ChannelServiceError.concurrentUpdate { continue }
        }
        throw ChannelServiceError.concurrentUpdate
    }

    public func acknowledgeCredentialCleanup(_ reference: String) throws {
        try refreshFromStore()
        guard state.pendingCredentialCleanup?.contains(reference) == true else { return }
        state.pendingCredentialCleanup?.removeAll { $0 == reference }
        try persist()
    }

    private func removeConnectionPersisted(id: UUID, retireCredentials: Bool = false) throws -> ChannelConnection {
        guard let value = state.connections.first(where: { $0.id == id }) else { throw ChannelServiceError.unknownConnection(id) }
        state.connections.removeAll { $0.id == id }
        if retireCredentials {
            let remainingKeys = Set(state.connections.flatMap { Self.credentialKeys($0) })
            let orphaned = Self.credentialKeys(value).subtracting(remainingKeys)
            state.retiredCredentialReferences = Set((state.retiredCredentialReferences ?? []) + Array(orphaned)).sorted()
            state.pendingCredentialCleanup = Set((state.pendingCredentialCleanup ?? []) + Array(orphaned)).sorted()
        }
        state.inbound.removeAll { $0.connectionID == id }
        state.deliveries.removeAll { $0.connectionID == id }
        state.failureWakes.removeAll { $0.connectionID == id }
        state.failureFollowUps?.removeAll { $0.connectionID == id }
        state.inboundReceipts?.removeAll { $0.connectionID == id }
        state.pendingAutomationEvents?.removeAll { $0.connectionID == id }
        state.inboundRuns?.removeAll { $0.receipt.connectionID == id }
        pruneInboundRedrives()
        pruneActivityOwners()
        state.publicationRevisions?[id.uuidString] = nil
        state.credentialRevisions?[id.uuidString] = nil
        try persist()
        // Do not tear down the live connection if the deletion failed to save.
        connectionRevisions[id] = nil
        profileRequests[id] = nil
        return value
    }

    public func start(
        connectionID: UUID,
        onInbound: @escaping @Sendable (ChannelEnvelope) async -> Void
    ) throws {
        try refreshFromStore()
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
        let retryDelay = inboundRetryDelay
        let retryState = ChannelInboundRetryState()
        let requireOrderedSource = connector is any ChannelBackpressuredConnector
        let task = Task { [weak self] in
            let receive: @Sendable (ChannelEnvelope) async throws -> Void = { [weak self] envelope in
                try Task.checkCancellation()
                guard let self else { throw CancellationError() }
                let accepted = try await self.ingestFromListener(envelope, connectionID: connectionID, token: token,
                                                                 requireOrderedSource: requireOrderedSource)
                retryState.madeProgress()
                if accepted {
                    await onInbound(envelope)
                }
                try Task.checkCancellation()
            }
            if let bounded = connector as? any ChannelBackpressuredConnector {
                var current = connection
                retrying: while !Task.isCancelled {
                    do {
                        try await bounded.consumeInbound(connection: current, receive: receive)
                        break
                    } catch {
                        if error is CancellationError || Task.isCancelled { break }
                        if retryState.shouldReport() {
                            await self?.recordListenerFailure(connectionID: connectionID, token: token, error: error)
                        }
                        guard Self.retryableInboundError(error) else { break }
                        while !Task.isCancelled {
                            let attempt = retryState.nextAttempt()
                            do {
                                try await retryDelay(attempt)
                                try Task.checkCancellation()
                                guard let updated = try await self?.listenerConnectionForRetry(connectionID: connectionID, token: token) else { break retrying }
                                current = updated
                                break
                            } catch {
                                if error is CancellationError || Task.isCancelled { break retrying }
                                guard Self.retryableInboundError(error) else { break retrying }
                            }
                        }
                    }
                }
            } else {
                do {
                    for try await envelope in connector.inbound(connection: connection) { try await receive(envelope) }
                } catch {
                    await self?.recordListenerFailure(connectionID: connectionID, token: token, error: error)
                }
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
        try ingest(envelope, authenticatedListener: false)
    }

    private func ingest(_ envelope: ChannelEnvelope, authenticatedListener: Bool) throws -> Bool {
        try refreshFromStore()
        guard let original = state.connections.first(where: { $0.id == envelope.connectionID }) else { throw ChannelServiceError.invalidEnvelope }
        let expectedConfiguration = ChannelPublication.configuration(original)
        let expectedRevision = publicationRevision(connectionID: original.id)
        for _ in 0..<5 {
            guard let current = state.connections.first(where: { $0.id == original.id }),
                  ChannelPublication.configuration(current) == expectedConfiguration,
                  publicationRevision(connectionID: original.id) == expectedRevision else { throw ChannelServiceError.concurrentUpdate }
            do { return try ingestOnce(envelope, authenticatedListener: authenticatedListener) }
            catch ChannelServiceError.concurrentUpdate { continue }
        }
        throw ChannelServiceError.concurrentUpdate
    }

    private func ingestOnce(_ envelope: ChannelEnvelope, authenticatedListener: Bool) throws -> Bool {
        guard state.connections.contains(where: { $0.id == envelope.connectionID }),
              !envelope.externalEventID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !envelope.address.channelID.isEmpty,
              !envelope.address.platform.isEmpty else {
            throw ChannelServiceError.invalidEnvelope
        }
        if envelope.channelScopedIdentity == true {
            guard let connection = state.connections.first(where: { $0.id == envelope.connectionID }),
                  ["slack", "discord"].contains(connection.connectorID),
                  connection.connectorID == envelope.address.platform,
                  Self.validChannelID(envelope.address.channelID),
                  SlackChannelConnector.channelIDs(connection.accountLabel).contains(envelope.address.channelID),
                  SlackChannelConnector.channelIDs(connection.accountLabel).count <= Self.maximumRetainedInboundEvents,
                  SlackChannelConnector.channelIDs(connection.accountLabel).allSatisfy(Self.validChannelID),
                  (connection.channelCursors?[envelope.address.channelID] != nil
                    || (connection.channelCursors?.count ?? 0) < Self.maximumRetainedInboundEvents),
                  let cursor = envelope.cursor, cursor == envelope.externalEventID,
                  ChannelCursorValidation.isValid(cursor, platform: connection.connectorID),
                  connection.channelCursors != nil || connection.cursor.map({ ChannelCursorValidation.isValid($0, platform: connection.connectorID) }) != false else {
                throw ChannelServiceError.invalidEnvelope
            }
        }
        guard !state.inbound.contains(where: {
            $0.connectionID == envelope.connectionID && $0.externalEventID == envelope.externalEventID
                && (envelope.channelScopedIdentity != true || $0.address.channelID == envelope.address.channelID)
        }) else { return false }
        if authenticatedListener {
            guard (state.pendingAutomationEvents?.count ?? 0) < Self.maximumRetainedInboundEvents else {
                throw ChannelServiceError.handoffQueueFull
            }
            guard let connection = state.connections.first(where: { $0.id == envelope.connectionID }),
                  connection.enabled, connection.connectorID == envelope.address.platform,
                  envelope.externalEventID.utf8.count <= 4_096, envelope.automationEventID.utf8.count <= 4_096,
                  envelope.timestamp.timeIntervalSince1970.isFinite,
                  !connection.authorizationAccountID.isEmpty, connection.authorizationAccountID.utf8.count <= 256,
                  !connection.authorizationAccountID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw ChannelServiceError.invalidEnvelope
            }
            _ = try ChannelAutomationHandoff.payloadJSON(envelope)
            if state.publicationRevisions?[connection.id.uuidString] == nil { advancePublicationRevision(connectionID: connection.id) }
            if state.pendingAutomationEvents == nil { state.pendingAutomationEvents = [] }
            let revision = publicationRevision(connectionID: connection.id)
            let credentialRevision = state.credentialRevisions?[connection.id.uuidString]
            state.pendingAutomationEvents?.append(.init(envelopeID: envelope.id, connectionID: connection.id,
                accountID: connection.authorizationAccountID, configurationRevision: revision, credentialRevision: credentialRevision))
        }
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
            let protected = Set((state.pendingAutomationEvents ?? []).map(\.envelopeID))
            while state.inbound.count > Self.maximumRetainedInboundEvents {
                guard let index = state.inbound.firstIndex(where: { !protected.contains($0.id) }) else { throw ChannelServiceError.invalidEnvelope }
                state.inbound.remove(at: index)
            }
            let retained = Set(state.inbound.map(\.id))
            state.inboundReceipts?.removeAll { !retained.contains($0.envelopeID) }
            state.inboundRuns?.removeAll { !retained.contains($0.receipt.envelopeID) }
            pruneInboundRedrives()
            pruneActivityOwners()
        }
        if let index = state.connections.firstIndex(where: { $0.id == envelope.connectionID }) {
            if envelope.channelScopedIdentity == true, let cursor = envelope.cursor {
                var connection = state.connections[index]
                let channels = SlackChannelConnector.channelIDs(connection.accountLabel)
                guard channels.contains(envelope.address.channelID) else { throw ChannelServiceError.invalidEnvelope }
                if connection.channelCursors == nil {
                    connection.channelCursors = [:]
                    if let legacy = connection.cursor {
                        for channel in channels { connection.channelCursors?[channel] = legacy }
                    }
                }
                if let existing = connection.channelCursors?[envelope.address.channelID] {
                    if cursor.compare(existing, options: .numeric) == .orderedDescending {
                        connection.channelCursors?[envelope.address.channelID] = cursor
                    }
                } else { connection.channelCursors?[envelope.address.channelID] = cursor }
                state.connections[index] = connection
            } else { state.connections[index].cursor = envelope.cursor ?? state.connections[index].cursor }
            state.connections[index].lastActivityAt = envelope.timestamp
        }
        try persist()
        return true
    }

    public func inboundEvents(connectionID: UUID? = nil) -> [ChannelEnvelope] {
        state.inbound.filter { connectionID == nil || $0.connectionID == connectionID }
    }

    public func pendingAutomationHandoffs(accountID: String) throws -> [ChannelAutomationHandoff] {
        try refreshFromStore()
        let connectionsByID = Dictionary(grouping: state.connections, by: \.id)
        let envelopesByID = Dictionary(grouping: state.inbound, by: \.id)
        return (state.pendingAutomationEvents ?? []).compactMap { receipt in
            guard receipt.accountID == accountID,
                  let connections = connectionsByID[receipt.connectionID], connections.count == 1,
                  let connection = connections.first, connection.enabled,
                  connection.authorizationAccountID == accountID,
                  publicationRevision(connectionID: connection.id) == receipt.configurationRevision,
                  state.credentialRevisions?[connection.id.uuidString] == receipt.credentialRevision,
                  let envelopes = envelopesByID[receipt.envelopeID], envelopes.count == 1,
                  let envelope = envelopes.first,
                  envelope.address.platform == connection.connectorID else { return nil }
            return ChannelAutomationHandoff(envelope: envelope, receipt: receipt, storeURL: storeURL)
        }
    }

    private func automationHandoffGroups(accountID: String) -> [ChannelAutomationHandoffGroup] {
        struct Key: Hashable { let connectionID: UUID; let availability: ChannelAutomationHandoffAvailability }
        let connections = Dictionary(grouping: state.connections, by: \.id)
        let envelopes = Dictionary(grouping: state.inbound, by: \.id)
        var groups: [Key: Set<PendingChannelAutomationEvent>] = [:]
        for receipt in state.pendingAutomationEvents ?? [] where receipt.accountID == accountID {
            let matches = connections[receipt.connectionID] ?? []
            let connection = matches.count == 1 ? matches.first : nil
            let current = connection.map {
                $0.enabled && $0.authorizationAccountID == accountID
                    && publicationRevision(connectionID: $0.id) == receipt.configurationRevision
                    && state.credentialRevisions?[$0.id.uuidString] == receipt.credentialRevision
                    && envelopes[receipt.envelopeID]?.first?.address.platform == $0.connectorID
            } ?? false
            let key = Key(connectionID: receipt.connectionID, availability: current ? .waiting : .sourceChanged)
            groups[key, default: []].insert(receipt)
        }
        return groups.map { key, receipts in
            let names = connections[key.connectionID] ?? []
            return ChannelAutomationHandoffGroup(accountID: accountID, connectionID: key.connectionID,
                connectionName: names.count == 1 && names[0].authorizationAccountID == accountID ? names[0].displayName : "",
                availability: key.availability, receipts: receipts, storeURL: storeURL.standardizedFileURL)
        }.sorted {
            let order = $0.connectionName.localizedCaseInsensitiveCompare($1.connectionName)
            if order != .orderedSame { return order == .orderedAscending }
            if $0.connectionID != $1.connectionID { return $0.connectionID.uuidString < $1.connectionID.uuidString }
            return $0.availability.rawValue < $1.availability.rawValue
        }
    }

    public func pendingAutomationHandoffGroups(accountID: String) throws -> [ChannelAutomationHandoffGroup] {
        try refreshFromStore()
        guard !accountID.isEmpty else { throw ChannelServiceError.invalidEnvelope }
        return automationHandoffGroups(accountID: accountID)
    }

    public func discardAutomationHandoffGroup(_ reviewed: ChannelAutomationHandoffGroup, accountID: String,
        commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() }) throws {
        try refreshFromStore()
        guard !accountID.isEmpty, reviewed.accountID == accountID, reviewed.storeURL == storeURL.standardizedFileURL,
              let current = automationHandoffGroups(accountID: accountID).first(where: {
                  $0.connectionID == reviewed.connectionID && $0.availability == reviewed.availability
              }), current.connectionName == reviewed.connectionName,
              current.receipts == reviewed.receipts, !current.receipts.isEmpty else {
            throw ChannelServiceError.concurrentUpdate
        }
        var committed = false
        do {
            try commit {
                guard !committed else { throw ChannelServiceError.concurrentUpdate }
                committed = true
                try Task.checkCancellation()
                state.pendingAutomationEvents?.removeAll { reviewed.receipts.contains($0) }
                try persist(checkCancellation: true)
            }
            guard committed else { throw ChannelServiceError.concurrentUpdate }
        } catch {
            state = persistedState
            throw error
        }
    }

    fileprivate static func commitAutomationHandoff(_ handoff: ChannelAutomationHandoff, _ operation: () throws -> Void) throws {
        try ChannelStoreLock.withLock(handoff.storeURL) {
            guard let bytes = try ChannelStoreLock.read(handoff.storeURL) else { throw CancellationError() }
            let current = try decodeState(bytes), receipt = handoff.receipt
            guard (current.pendingAutomationEvents ?? []).contains(receipt),
                  let connection = current.connections.first(where: { $0.id == receipt.connectionID && $0.enabled }),
                  connection.authorizationAccountID == receipt.accountID,
                  current.publicationRevisions?[connection.id.uuidString] == receipt.configurationRevision,
                  current.credentialRevisions?[connection.id.uuidString] == receipt.credentialRevision,
                  let envelope = current.inbound.first(where: { $0.id == receipt.envelopeID }),
                  envelope.address.platform == connection.connectorID, sameEnvelope(envelope, handoff.envelope) else {
                throw CancellationError()
            }
            try Task.checkCancellation()
            try operation()
        }
    }

    public func acknowledgeAutomationHandoff(_ handoff: ChannelAutomationHandoff) throws {
        try refreshFromStore()
        guard let index = state.pendingAutomationEvents?.firstIndex(of: handoff.receipt) else { return }
        guard let current = state.inbound.first(where: { $0.id == handoff.receipt.envelopeID }),
              Self.sameEnvelope(current, handoff.envelope) else { throw ChannelServiceError.concurrentUpdate }
        state.pendingAutomationEvents?.remove(at: index)
        try persist()
    }

    public func inboundRuns() -> [ChannelInboundRun] { state.inboundRuns ?? [] }

    /// Read-only source resolution for a fresh local human card response. This
    /// never resumes/claims the old wake and never admits a delivery. Replaced
    /// routes, legacy imports, interrupted wakes, and expired receipts fail shut.
    public func inboundCardEnvelope(runID: UUID, messageID: UUID, conversationID: UUID,
                                    accountID: String, agentID: UUID) throws -> ChannelEnvelope {
        try refreshFromStore()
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
        guard (try? refreshFromStore()) != nil else { return [] }
        return state.inbound.filter { envelope in
            guard let receipt = state.inboundReceipts?.first(where: { $0.envelopeID == envelope.id }),
                  receipt.accountID == accountID, inboundReceiptIsCurrent(receipt),
                  !(state.inboundRuns ?? []).contains(where: { $0.receipt.envelopeID == envelope.id }) else { return false }
            return true
        }
    }

    public func prepareInbound(_ envelope: ChannelEnvelope, accountID: String,
                              invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        try refreshFromStore()
        guard state.inbound.contains(where: { Self.sameEnvelope($0, envelope) }),
              let receipt = state.inboundReceipts?.first(where: { $0.envelopeID == envelope.id }),
              receipt.accountID == accountID, inboundReceiptIsCurrent(receipt),
              !(state.inboundRuns ?? []).contains(where: { $0.receipt.envelopeID == envelope.id }) else { throw CancellationError() }
        let admission = ChannelInboundAdmission(receipt: receipt, envelope: envelope,
            issuerID: publicationIssuerID, credentialRevision: state.credentialRevisions?[receipt.connectionID.uuidString], invalidate: invalidate)
        inboundAdmissions.removeAll { $0.value?.isActive != true }
        inboundAdmissions.append(.init(value: admission))
        return admission
    }

    public func claimInbound(_ admission: ChannelInboundAdmission, conversationID: UUID,
                             runID: UUID, messageID: UUID, at date: Date,
                             commit: @Sendable (_ operation: () throws -> Void) throws -> Void = { try $0() }) throws -> ChannelInboundRun {
        try refreshFromStore()
        try admission.check()
        guard date.timeIntervalSince1970.isFinite, runID != messageID, admission.issuerID == publicationIssuerID,
              admission.credentialRevision == state.credentialRevisions?[admission.receipt.connectionID.uuidString],
              state.inboundReceipts?.contains(admission.receipt) == true, admission.receipt.isConsistent(with: admission.envelope),
              inboundReceiptIsCurrent(admission.receipt), state.inbound.contains(where: { Self.sameEnvelope($0, admission.envelope) }),
              !(state.inboundRuns ?? []).contains(where: { $0.id == runID || $0.messageID == messageID
                  || $0.id == messageID || $0.messageID == runID || $0.receipt.envelopeID == admission.envelope.id }) else { throw CancellationError() }
        let run = ChannelInboundRun(id: runID, receipt: admission.receipt, conversationID: conversationID,
            messageID: messageID, startedAt: date, status: .running)
        try admission.withCurrent {
            try commit {
                if state.inboundRuns == nil { state.inboundRuns = [] }
                state.inboundRuns?.append(run)
                setActivityOwner("inbound", run.id)
                setInboundCredentialRevision(admission.credentialRevision, runID: run.id)
                try persist()
            }
        }
        return run
    }

    public func isInboundCurrent(_ admission: ChannelInboundAdmission, run: ChannelInboundRun) -> Bool {
        guard (try? refreshFromStore()) != nil else { return false }
        return admission.isActive && admission.issuerID == publicationIssuerID && inboundReceiptIsCurrent(admission.receipt)
            && admission.credentialRevision == state.credentialRevisions?[admission.receipt.connectionID.uuidString]
            && state.activityOwners?[Self.activityKey("inbound", run.id)] == activityLease.id
            && admission.receipt == run.receipt && state.inbound.contains(where: { Self.sameEnvelope($0, admission.envelope) })
            && state.inboundRuns?.contains(where: { Self.sameInboundIdentity($0, run) && $0.status == .running }) == true
    }

    public func finishInbound(_ run: ChannelInboundRun, status: ChannelInboundRun.Status, at date: Date) throws {
        guard status != .running, date.timeIntervalSince1970.isFinite else { return }
        for _ in 0..<5 {
            guard state.activityOwners?[Self.activityKey("inbound", run.id)] == activityLease.id,
                  let index = state.inboundRuns?.firstIndex(where: { Self.sameInboundIdentity($0, run) && $0.status == .running }) else { return }
            // A foreign configuration change can race a finishing callback.
            // Do not claim success for an admission that is no longer current.
            let credentialMatches = state.inboundCredentialRevisions?[run.id.uuidString] == state.credentialRevisions?[run.receipt.connectionID.uuidString]
            let effectiveStatus: ChannelInboundRun.Status = status == .completed && (!inboundReceiptIsCurrent(run.receipt) || !credentialMatches) ? .cancelled : status
            state.inboundRuns?[index].status = effectiveStatus
            state.inboundRuns?[index].finishedAt = max(date, run.startedAt)
            state.activityOwners?.removeValue(forKey: Self.activityKey("inbound", run.id))
            state.inboundCredentialRevisions?.removeValue(forKey: run.id.uuidString)
            do { try persist(); return } catch ChannelServiceError.concurrentUpdate { continue }
        }
        throw ChannelServiceError.concurrentUpdate
    }

    public func prepareInboundInterruption(_ admission: ChannelInboundAdmission, run: ChannelInboundRun,
                                          invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        try admission.check()
        guard isInboundCurrent(admission, run: run) else { throw CancellationError() }
        let fence = ChannelInboundAdmission(receipt: admission.receipt, envelope: admission.envelope,
            issuerID: publicationIssuerID, credentialRevision: admission.credentialRevision, invalidate: invalidate)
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
            issuerID: publicationIssuerID, credentialRevision: admission.credentialRevision, invalidate: invalidate)
        let redrive = ChannelInboundRedrive(originalRun: run, fence: fence)
        inboundAdmissions.append(.init(value: fence))
        inboundRedrives.append(.init(value: redrive))
        return redrive
    }

    public func prepareInboundRedrive(_ redrive: ChannelInboundRedrive, accountID: String,
                                     invalidate: @escaping @Sendable () -> Void) throws -> ChannelInboundAdmission {
        try validateInboundRedrive(redrive, accountID: accountID)
        let admission = ChannelInboundAdmission(receipt: redrive.originalRun.receipt, envelope: redrive.envelope,
            issuerID: publicationIssuerID, credentialRevision: redrive.fence.credentialRevision, invalidate: invalidate)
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
                    setActivityOwner("inbound", run.id)
                    setInboundCredentialRevision(admission.credentialRevision, runID: run.id)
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
        try refreshFromStore()
        try redrive.check()
        let original = redrive.originalRun
        var cancelled = original
        cancelled.status = .cancelled
        cancelled.finishedAt = state.inboundRuns?.first(where: { $0.id == original.id })?.finishedAt
        guard original.status == .running, redrive.fence.issuerID == publicationIssuerID,
              redrive.fence.credentialRevision == state.credentialRevisions?[original.receipt.connectionID.uuidString],
              original.receipt.accountID == accountID, cancelled.finishedAt != nil,
              state.inboundRuns?.contains(where: { Self.sameInboundIdentity($0, cancelled) && $0.status == .cancelled && $0.finishedAt != nil }) == true,
              state.inboundReceipts?.contains(original.receipt) == true,
              original.receipt.isConsistent(with: redrive.envelope), inboundReceiptIsCurrent(original.receipt),
              state.inbound.contains(where: { Self.sameEnvelope($0, redrive.envelope) }),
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

    private func setActivityOwner(_ kind: String, _ id: UUID) {
        if state.activityOwners == nil { state.activityOwners = [:] }
        state.activityOwners?[Self.activityKey(kind, id)] = activityLease.id
    }

    private func setInboundCredentialRevision(_ revision: UUID?, runID: UUID) {
        if let revision {
            if state.inboundCredentialRevisions == nil { state.inboundCredentialRevisions = [:] }
            state.inboundCredentialRevisions?[runID.uuidString] = revision
        } else { state.inboundCredentialRevisions?.removeValue(forKey: runID.uuidString) }
    }

    private func pruneActivityOwners() {
        let retained = Set(state.deliveries.filter { $0.status == .sending }.map { Self.activityKey("delivery", $0.id) })
            .union((state.inboundRuns ?? []).filter { $0.status == .running }.map { Self.activityKey("inbound", $0.id) })
            .union((state.failureFollowUps ?? []).filter { $0.status == .running }.map { Self.activityKey("followup", $0.id) })
        let owners = state.activityOwners
        state.activityOwners = owners?.filter { retained.contains($0.key) }
        let inboundIDs = Set((state.inboundRuns ?? []).filter { $0.status == .running }.map { $0.id.uuidString })
        let credentials = state.inboundCredentialRevisions
        state.inboundCredentialRevisions = credentials?.filter { inboundIDs.contains($0.key) }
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
        try refreshFromStore()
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
            credentialRevision: state.credentialRevisions?[connection.id.uuidString],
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
                  state.credentialRevisions?[proposal.connectionID.uuidString] == proposal.credentialRevision,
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
                    agentID: proposal.agentID, configurationRevision: proposal.configurationRevision,
                    credentialRevision: proposal.credentialRevision)
                return try enqueue(proposal.outbound, to: proposal.address, connectionID: proposal.connectionID,
                    idempotencyKey: idempotencyKey, at: at, authorization: authorization, origin: origin)
            } catch ChannelServiceError.concurrentUpdate {
                // persist() adopted the other instance's snapshot; keep it.
                throw ChannelServiceError.concurrentUpdate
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
        guard (try? recoverAbandonedActivities(now: now)) != nil else { return }
        let previouslyPending = Set(pendingDeliveryOutcomes.keys)
        for (id, outcome) in Array(pendingDeliveryOutcomes) where settleDelivery(id: id, outcome: outcome) {
            pendingDeliveryOutcomes.removeValue(forKey: id)
        }
        let dueIDs = state.deliveries.filter {
            !previouslyPending.contains($0.id) && ($0.status == .queued || $0.status == .retrying) && $0.nextAttemptAt <= now
        }.map(\.id)
        for id in dueIDs { await attempt(id: id, now: now) }
    }

    public func deliveries() -> [ChannelDelivery] { state.deliveries }

    /// Returns the authoritative persisted delivery record for one enqueue.
    /// Callers must not infer delivery merely because `enqueue` succeeded.
    public func delivery(id: UUID) -> ChannelDelivery? {
        state.deliveries.first(where: { $0.id == id })
    }
    public func verifiedDelivery(id: UUID) throws -> ChannelDelivery? {
        try refreshFromStore()
        return state.deliveries.first(where: { $0.id == id })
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
            setActivityOwner("followup", record.id)
            try persist()
        }
        return record
    }

    public func isFailureFollowUpCurrent(_ expected: ChannelFailureFollowUp) -> Bool {
        guard (try? refreshFromStore()) != nil else { return false }
        return expected.status == .running && state.failureFollowUps?.contains(where: { Self.sameFollowUpIdentity($0, expected) && $0.status == .running }) == true
            && state.activityOwners?[Self.activityKey("followup", expected.id)] == activityLease.id
            && state.failureWakes.contains(where: {
                $0.id == expected.id && $0.deliveryID == expected.deliveryID && $0.connectionID == expected.connectionID
            }) && state.deliveries.contains(where: { expected.isConsistent(with: $0) })
    }

    /// Finishes only this already admitted run. No new run, publication, or
    /// authority is created, including when the host account has since changed.
    public func finishFailureFollowUp(_ expected: ChannelFailureFollowUp,
        status: ChannelFailureFollowUp.Status, at: Date = Date()
    ) throws {
        guard status != .running, at.timeIntervalSince1970.isFinite else { return }
        try refreshFromStore()
        for _ in 0..<5 {
            guard state.activityOwners?[Self.activityKey("followup", expected.id)] == activityLease.id,
                  isFailureFollowUpCurrent(expected),
                  let index = state.failureFollowUps?.firstIndex(where: { Self.sameFollowUpIdentity($0, expected) && $0.status == .running }) else { return }
            state.failureFollowUps?[index].status = status
            state.failureFollowUps?[index].finishedAt = max(at, expected.startedAt)
            state.activityOwners?.removeValue(forKey: Self.activityKey("followup", expected.id))
            do { try persist(); return } catch ChannelServiceError.concurrentUpdate { continue }
        }
        throw ChannelServiceError.concurrentUpdate
    }

    public func acknowledgeFailureWake(id: UUID, at: Date = Date()) throws {
        guard at.timeIntervalSince1970.isFinite else { throw ChannelServiceError.invalidEnvelope }
        if let index = state.failureFollowUps?.firstIndex(where: { $0.id == id && $0.status == .running }) {
            let startedAt = state.failureFollowUps?[index].startedAt ?? at
            state.failureFollowUps?[index].status = .cancelled
            state.failureFollowUps?[index].finishedAt = max(at, startedAt)
            state.activityOwners?.removeValue(forKey: Self.activityKey("followup", id))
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
                      state.publicationRevisions?[connection.id.uuidString] == authorization.configurationRevision,
                      state.credentialRevisions?[connection.id.uuidString] == authorization.credentialRevision else {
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
        setActivityOwner("delivery", delivery.id)
        do { try persist() } catch { return }
        let outcome: DeliveryOutcome
        do {
            try await connector.send(delivery.outbound, to: delivery.address, connection: connection, idempotencyKey: delivery.idempotencyKey)
            outcome = .delivered(now)
        } catch {
            let permanent: Bool
            if case ChannelServiceError.authExpired = error { permanent = true } else { permanent = false }
            outcome = .failed(error.localizedDescription, .classify(error), now, permanent: permanent)
        }
        pendingDeliveryOutcomes[id] = outcome
        if settleDelivery(id: id, outcome: outcome) { pendingDeliveryOutcomes.removeValue(forKey: id) }
    }

    /// The network call already happened. Merge its known outcome into the
    /// latest snapshot rather than losing it to an unrelated concurrent write.
    private func settleDelivery(id: UUID, outcome: DeliveryOutcome) -> Bool {
        for _ in 0..<5 {
            guard let index = state.deliveries.firstIndex(where: { $0.id == id }),
                  state.deliveries[index].status == .sending,
                  state.activityOwners?[Self.activityKey("delivery", id)] == activityLease.id else { return true }
            switch outcome {
            case .delivered(let now):
                state.deliveries[index].status = .delivered
                state.deliveries[index].deliveredAt = now
                state.deliveries[index].lastError = nil
                let connectionID = state.deliveries[index].connectionID
                if let connectionIndex = state.connections.firstIndex(where: { $0.id == connectionID }) {
                    state.connections[connectionIndex].lastActivityAt = now
                }
            case .failed(let error, let reason, let now, let permanent):
                state.deliveries[index].lastError = error
                if permanent || state.deliveries[index].attemptCount >= Self.maximumAttempts {
                    state.deliveries[index].status = .deadLetter
                    let delivery = state.deliveries[index]
                    if !state.failureWakes.contains(where: { $0.deliveryID == id }) {
                        state.failureWakes.append(.init(connectionID: delivery.connectionID, deliveryID: id,
                            error: error, createdAt: now, reason: reason))
                    }
                } else {
                    state.deliveries[index].status = .retrying
                    let delay = pow(2.0, Double(max(0, state.deliveries[index].attemptCount - 1)))
                    state.deliveries[index].nextAttemptAt = now.addingTimeInterval(delay)
                }
            }
            state.activityOwners?.removeValue(forKey: Self.activityKey("delivery", id))
            do { try persist(); return true }
            catch ChannelServiceError.concurrentUpdate { continue }
            catch { return false }
        }
        return false
    }

    private func scheduleFailure(index: Int, error: String, reason: ChannelFailureReason, now: Date) {
        state.deliveries[index].lastError = error
        if state.deliveries[index].attemptCount >= Self.maximumAttempts {
            deadLetter(index: index, error: error, reason: reason, now: now)
        } else {
            state.deliveries[index].status = .retrying
            let deliveryID = state.deliveries[index].id
            state.activityOwners?.removeValue(forKey: Self.activityKey("delivery", deliveryID))
            let delay = pow(2.0, Double(max(0, state.deliveries[index].attemptCount - 1)))
            state.deliveries[index].nextAttemptAt = now.addingTimeInterval(delay)
            try? persist()
        }
    }

    private func deadLetter(index: Int, error: String, reason: ChannelFailureReason, now: Date) {
        state.deliveries[index].status = .deadLetter
        let deliveryID = state.deliveries[index].id
        state.activityOwners?.removeValue(forKey: Self.activityKey("delivery", deliveryID))
        state.deliveries[index].lastError = error
        let delivery = state.deliveries[index]
        if !state.failureWakes.contains(where: { $0.deliveryID == delivery.id }) {
            state.failureWakes.append(.init(connectionID: delivery.connectionID, deliveryID: delivery.id,
                error: error, createdAt: now, reason: reason))
        }
        try? persist()
    }

    private func ingestFromListener(_ envelope: ChannelEnvelope, connectionID: UUID, token: UUID,
                                    requireOrderedSource: Bool) throws -> Bool {
        try refreshFromStore()
        guard !Task.isCancelled, listeners[connectionID]?.token == token else { throw CancellationError() }
        guard envelope.connectionID == connectionID,
              let connection = state.connections.first(where: { $0.id == connectionID }), connection.enabled,
              envelope.address.platform == connection.connectorID else {
            if requireOrderedSource { throw ChannelServiceError.invalidEnvelope }
            return false
        }
        return try ingest(envelope, authenticatedListener: true)
    }

    private func listenerConnectionForRetry(connectionID: UUID, token: UUID) throws -> ChannelConnection? {
        guard listeners[connectionID]?.token == token else { return nil }
        try refreshFromStore()
        guard listeners[connectionID]?.token == token else { return nil }
        return state.connections.first { $0.id == connectionID && $0.enabled }
    }

    private static func retryableInboundError(_ error: Error) -> Bool {
        if let channel = error as? ChannelServiceError { return channel == .handoffQueueFull || channel == .concurrentUpdate }
        if let rest = error as? RESTChannelConnectorError, case .temporarilyUnavailable = rest { return true }
        if error is POSIXError || error is CocoaError { return true }
        if let url = error as? URLError {
            return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                    .notConnectedToInternet, .resourceUnavailable].contains(url.code)
        }
        return false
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

    private func persist(checkCancellation: Bool = false) throws {
        var latest: (ChannelPersistentState, Data?)?
        do {
            var next = state
            next.storeRevision = UUID()
            let data = try Self.encode(next)
            try ChannelStoreLock.withLock(storeURL) {
                if checkCancellation { try Task.checkCancellation() }
                let current = try ChannelStoreLock.read(storeURL)
                guard current == persistedBytes else {
                    latest = (try current.map(Self.decodeState) ?? .init(), current)
                    throw ChannelServiceError.concurrentUpdate
                }
                try Self.write(data, to: storeURL)
                try afterStoreWrite()
            }
            state = next; persistedState = next; persistedBytes = data
            storageRevision = UUID()
        } catch {
            if let latest {
                adoptExternalState(latest)
            } else { state = persistedState }
            throw error
        }
    }

    private func refreshFromStore() throws {
        let bytes = try ChannelStoreLock.withLock(storeURL) { try ChannelStoreLock.read(storeURL) }
        guard bytes != persistedBytes else { return }
        adoptExternalState((try bytes.map(Self.decodeState) ?? .init(), bytes))
    }

    private func recoverAbandonedActivities(now: Date) throws {
        let latest: (ChannelPersistentState, Data?) = try ChannelStoreLock.withLock(storeURL) {
            guard let bytes = try ChannelStoreLock.read(storeURL) else { return (.init(), nil) }
            var current = try Self.decodeState(bytes)
            guard try Self.recoverAbandoned(in: &current, storeURL: storeURL, now: now) else { return (current, bytes) }
            current.storeRevision = UUID()
            let updated = try Self.encode(current)
            try Self.write(updated, to: storeURL)
            return (current, updated)
        }
        if latest.1 != persistedBytes { adoptExternalState(latest) }
    }

    /// Do not invoke admission callbacks under a caller's scope/receipt locks.
    /// Retire listener tokens immediately, then cancel work after returning.
    private func adoptExternalState(_ latest: (ChannelPersistentState, Data?)) {
        let old = persistedState
        let ids = Set(old.connections.map(\.id)).union(latest.0.connections.map(\.id))
        let changed = Set(ids.filter { id in
            let before = old.connections.first { $0.id == id }.map(ChannelPublication.configuration)
            let after = latest.0.connections.first { $0.id == id }.map(ChannelPublication.configuration)
            return before != after || old.publicationRevisions?[id.uuidString] != latest.0.publicationRevisions?[id.uuidString]
                || old.credentialRevisions?[id.uuidString] != latest.0.credentialRevisions?[id.uuidString]
        })
        state = latest.0; persistedState = latest.0; persistedBytes = latest.1; storageRevision = UUID()
        var cancelled: [Task<Void, Never>] = []
        for id in changed {
            connectionRevisions[id] = UUID(); profileRequests[id] = nil
            if let listener = listeners.removeValue(forKey: id) { cancelled.append(listener.task) }
        }
        let admissions = inboundAdmissions.compactMap(\.value).filter { changed.contains($0.receipt.connectionID) }
        inboundAdmissions.removeAll { $0.value == nil || $0.value.map { changed.contains($0.receipt.connectionID) } == true }
        if !cancelled.isEmpty || !admissions.isEmpty {
            let tasks = cancelled
            Task.detached { for task in tasks { task.cancel() }; for admission in admissions { admission.close() } }
        }
    }

    private func publicationRevision(connectionID: UUID) -> UUID {
        state.publicationRevisions?[connectionID.uuidString] ?? publicationIssuerID
    }
    private func advancePublicationRevision(connectionID: UUID) {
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

    private static func encode(_ state: ChannelPersistentState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(state)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
