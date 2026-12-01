import Foundation
import Dispatch
import FiliconDomain
import CSQLite

/// Synchronous host fence around the final database write, not an async check
/// before a storage/quota hop. The supplied operation must be called once.
public typealias ConversationCommitGuard = @Sendable (_ operation: () throws -> Void) throws -> Void

/// The ownership observed when preparing a write. `absent` also covers a new
/// conversation that has not yet been persisted.
public enum ConversationOwnershipExpectation: Sendable, Equatable {
    case absent
    case present(binding: DirectConversationAgentBinding?, hiddenAt: Date?)
}

public enum BoundConversationLookupError: Error, Equatable, Sendable {
    case ambiguous
    case invalidAccount
}

struct WeakConversationUnreadObservation {
    weak var value: ConversationUnreadObservation?
}

public actor ConversationRepository {
    public static let currentSchemaVersion = 21
    // SQLite, recovery locks and synchronous commit fences may block. Run
    // each repository's serialized work on Dispatch rather than occupying the
    // cooperative Swift executor while another task needs to make progress.
    private nonisolated let databaseExecutor = DispatchSerialQueue(label: "Filicon.ConversationRepository")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { databaseExecutor.asUnownedSerialExecutor() }
    let database: SQLiteDatabase
    let observationDatabaseIdentity: ConversationDatabaseIdentity
    private var bindingLeases: [ConversationBindingLease] = []
    var unreadObservations: [WeakConversationUnreadObservation] = []
    public nonisolated let initialRecoveryReport: PersistenceRecoveryReport?

    public init(databaseURL: URL) throws {
        let prepared = try ConversationRecovery.withPreparedDatabase(databaseURL: databaseURL) { report in
            let database = try SQLiteDatabase(url: databaseURL)
            let identity = try ConversationDatabaseIdentity.capture(databaseURL)
            try database.configure()
            try Self.migrate(database)
            try Self.reconcileGlobalSearchIndexes(database)
            try ConversationRecovery.verifyIntegrity(database)
            return (report, database, identity)
        }
        initialRecoveryReport = prepared.0
        database = prepared.1
        observationDatabaseIdentity = prepared.2
    }

    public func schemaVersion() throws -> Int {
        let statement = try database.prepare("SELECT version FROM schema_version WHERE singleton = 1", operation: "read schema version")
        return try statement.step() == SQLITE_ROW ? statement.int(0) : 0
    }

    public func load() throws -> [Conversation] {
        let conversations = try database.prepare("SELECT id, title, provider_id, model_id, updated_at, hidden_at, reasoning_effort, message_addresses_json, agent_binding_json FROM conversations ORDER BY updated_at DESC, id DESC", operation: "load conversations")
        let messages = try database.prepare("SELECT id, role, text, created_at, attachments_json, delivery_status, delivery_error, reasoning_text, tool_activities_json, reply_to_message_id, reactions_json, transcript_cards_json, short_address, agent_message_source_json, remote_attachment_json, remote_images_json, image_gallery_layout_json, external_channel_source_json FROM messages WHERE conversation_id = ? ORDER BY ordinal", operation: "load messages")
        var result: [Conversation] = []
        while try conversations.step() == SQLITE_ROW {
            var conversation = try Self.decodeConversationMetadata(conversations)
            let id = conversation.id
            try messages.bind(id.uuidString, at: 1)
            var rows: [ChatMessage] = []
            while try messages.step() == SQLITE_ROW {
                rows.append(try Self.decodeMessage(messages))
            }
            messages.reset()
            conversation.messages = rows
            result.append(conversation)
        }
        return result
    }

    /// Resolves the exact durable binding across all histories, including hidden
    /// chats. Runs without suspension on the repository actor; a paged UI snapshot
    /// cannot establish uniqueness. This is metadata only, not a history load.
    public func uniqueBoundConversation(accountID: String, agentID: UUID) throws -> Conversation? {
        guard !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BoundConversationLookupError.invalidAccount
        }
        let rows = try database.prepare("SELECT id, title, provider_id, model_id, updated_at, hidden_at, reasoning_effort, message_addresses_json, agent_binding_json FROM conversations", operation: "resolve unique agent conversation")
        let binding = DirectConversationAgentBinding(accountID: accountID, agentID: agentID)
        var match: Conversation?
        while try rows.step() == SQLITE_ROW {
            let conversation = try Self.decodeConversationMetadata(rows)
            guard conversation.agentBinding == binding else { continue }
            guard match == nil else { throw BoundConversationLookupError.ambiguous }
            match = conversation
        }
        return match
    }

    /// Lookup and registration have no suspension between them. The lease only
    /// protects mutations through this repository, not independent processes.
    public func leaseUniqueBinding(accountID: String, agentID: UUID, conversationID: UUID) throws -> ConversationBindingLease {
        bindingLeases.removeAll { !$0.isActive }
        let lease = try database.transaction("lease conversation binding") {
            guard let value = try uniqueBoundConversation(accountID: accountID, agentID: agentID),
                  value.id == conversationID, let binding = value.agentBinding else { throw CancellationError() }
            let row = try database.prepare("SELECT token FROM conversation_recreations WHERE id=?", operation: "lease conversation incarnation")
            try row.bind(conversationID.uuidString, at: 1)
            let token: UUID?
            if try row.step() == SQLITE_ROW {
                let raw = row.text(0)
                guard let parsed = UUID(uuidString: raw), parsed.uuidString == raw else { throw PersistenceError.corrupt(operation: "invalid conversation incarnation") }
                token = parsed
            } else { token = nil }
            return ConversationBindingLease(conversationID: conversationID, binding: binding, legacyHiddenAt: value.hiddenAt, recreationToken: token)
        }
        bindingLeases.append(lease)
        return lease
    }

    /// Native channel owner resolution is atomic with creation. Existing hidden
    /// or duplicate owners never cause a second history to be manufactured.
    public func resolveInboundOwner(_ candidate: Conversation, commit: ConversationCommitGuard) throws -> Conversation {
        guard let binding = candidate.agentBinding, candidate.messages.isEmpty,
              candidate.hiddenAt == nil, candidate.updatedAt.timeIntervalSince1970.isFinite else { throw CancellationError() }
        if let existing = try uniqueBoundConversation(accountID: binding.accountID, agentID: binding.agentID) { return existing }
        var result: Conversation?
        try commit {
            guard result == nil else { throw CancellationError() }
            revokeOwnershipAffectedByUpsert(candidate)
            result = try withUnreadObservationTransaction("resolve incoming conversation owner") {
                // Another process may create or bind the owner while the
                // caller waits at its final host authorization fence.
                if let existing = try uniqueBoundConversation(accountID: binding.accountID, agentID: binding.agentID) {
                    return existing
                }
                var values = try load()
                guard !values.contains(where: { $0.id == candidate.id }) else { throw CancellationError() }
                values.append(candidate)
                try persistInTransaction(values, activityAt: candidate.updatedAt, historicalImport: false, only: candidate.id)
                return candidate
            }
        }
        guard let result else { throw CancellationError() }
        return result
    }

    public func receiveExternalChannel(_ message: ChatMessage, bindingLease: ConversationBindingLease,
                                       activityAt: Date, commit: ConversationCommitGuard) throws -> Conversation {
        guard let source = message.externalChannelSource, message.hasValidExternalChannelSource,
              source.owner == bindingLease.binding, source.conversationID == bindingLease.conversationID,
              bindingLease.legacyHiddenAt == nil,
              let owner = try uniqueBoundConversation(accountID: source.owner.accountID, agentID: source.owner.agentID),
              owner.id == source.conversationID, owner.hiddenAt == nil else { throw CancellationError() }
        var values = try load()
        guard let index = values.firstIndex(where: { $0.id == source.conversationID }) else { throw CancellationError() }
        let before = values[index]
        if let existing = values[index].messages.first(where: { $0.externalChannelSource?.envelopeID == source.envelopeID }) {
            var copy = existing; copy.shortAddress = nil; copy.reactions = []
            guard copy == message else { throw CancellationError() }
            try commit {
                try bindingLease.withValidBinding {
                    try validateTargetedSnapshot(before, recreationToken: bindingLease.recreationToken, requireUniqueBinding: true)
                }
            }
            return values[index]
        }
        guard !values.contains(where: { $0.messages.contains(where: { $0.id == message.id }) }) else { throw CancellationError() }
        values[index].messages.append(message)
        values[index].updatedAt = max(values[index].updatedAt, activityAt)
        DirectMessageAddressing.assignMissing(in: &values[index])
        try commit {
            try bindingLease.withValidBinding {
                try persistTargetedChange(values[index], expected: before, activityAt: activityAt, requireUniqueBinding: true,
                    recreationToken: bindingLease.recreationToken)
            }
        }
        return values[index]
    }

    /// Loads one stable keyset page of conversation metadata. The canonical
    /// `load()` API remains the full snapshot API, including every message.
    public func conversationPage(_ request: ConversationPageRequest = ConversationPageRequest()) throws -> ConversationPage {
        let limit = Self.normalizedLimit(request.limit)
        let sql: String
        if request.after == nil {
            sql = "SELECT id, title, provider_id, model_id, updated_at, hidden_at, reasoning_effort, message_addresses_json, agent_binding_json, (SELECT token FROM conversation_recreations WHERE conversation_recreations.id=conversations.id) FROM conversations ORDER BY updated_at DESC, id DESC LIMIT ?"
        } else {
            sql = "SELECT id, title, provider_id, model_id, updated_at, hidden_at, reasoning_effort, message_addresses_json, agent_binding_json, (SELECT token FROM conversation_recreations WHERE conversation_recreations.id=conversations.id) FROM conversations WHERE updated_at < ? OR (updated_at = ? AND id < ?) ORDER BY updated_at DESC, id DESC LIMIT ?"
        }
        let statement = try database.prepare(sql, operation: "page conversations")
        if let cursor = request.after {
            let timestamp = cursor.updatedAt.timeIntervalSince1970
            try statement.bind(timestamp, at: 1)
            try statement.bind(timestamp, at: 2)
            try statement.bind(cursor.id.uuidString, at: 3)
            try statement.bind(limit + 1, at: 4)
        } else {
            try statement.bind(limit + 1, at: 1)
        }

        var values: [Conversation] = []
        var tokens: [UUID: UUID] = [:]
        while try statement.step() == SQLITE_ROW {
            let value = try Self.decodeConversationMetadata(statement)
            let raw = statement.text(9)
            if !raw.isEmpty {
                guard let token = UUID(uuidString: raw), token.uuidString == raw else { throw PersistenceError.corrupt(operation: "invalid conversation incarnation") }
                tokens[value.id] = token
            }
            values.append(value)
        }
        let hasMore = values.count > limit
        if hasMore { tokens.removeValue(forKey: values.removeLast().id) }
        let nextCursor = hasMore ? values.last.map { ConversationCursor(updatedAt: $0.updatedAt, id: $0.id) } : nil
        return ConversationPage(fence: request.fence, items: values, nextCursor: nextCursor, hasMore: hasMore, recreationTokens: tokens)
    }

    /// Keep the message page and its incarnation from the same read snapshot.
    public func messagePageWithIncarnation(conversationID: UUID, request: MessagePageRequest = MessagePageRequest()) throws -> (page: MessagePage, recreationToken: UUID?) {
        try database.transaction("load message page incarnation") {
            let row = try database.prepare("SELECT r.token FROM conversations c LEFT JOIN conversation_recreations r ON r.id=c.id WHERE c.id=?", operation: "load message page incarnation")
            try row.bind(conversationID.uuidString, at: 1)
            guard try row.step() == SQLITE_ROW else { throw PersistenceError.conversationDeleted(conversationID) }
            let raw = row.text(0)
            let token: UUID?
            if raw.isEmpty { token = nil }
            else {
                guard let value = UUID(uuidString: raw), value.uuidString == raw else { throw PersistenceError.corrupt(operation: "invalid conversation incarnation") }
                token = value
            }
            return (try messagePage(conversationID: conversationID, request: request), token)
        }
    }

    /// Loads messages backwards from the newest row using `(ordinal, id)` as
    /// the keyset while returning each individual page in chronological order.
    public func messagePage(conversationID: UUID, request: MessagePageRequest = MessagePageRequest()) throws -> MessagePage {
        let limit = Self.normalizedLimit(request.limit)
        let sql: String
        if request.before == nil {
            sql = "SELECT id, role, text, created_at, attachments_json, delivery_status, delivery_error, reasoning_text, tool_activities_json, reply_to_message_id, reactions_json, transcript_cards_json, short_address, agent_message_source_json, remote_attachment_json, remote_images_json, image_gallery_layout_json, external_channel_source_json, ordinal FROM messages WHERE conversation_id = ? ORDER BY ordinal DESC, id DESC LIMIT ?"
        } else {
            sql = "SELECT id, role, text, created_at, attachments_json, delivery_status, delivery_error, reasoning_text, tool_activities_json, reply_to_message_id, reactions_json, transcript_cards_json, short_address, agent_message_source_json, remote_attachment_json, remote_images_json, image_gallery_layout_json, external_channel_source_json, ordinal FROM messages WHERE conversation_id = ? AND (ordinal < ? OR (ordinal = ? AND id < ?)) ORDER BY ordinal DESC, id DESC LIMIT ?"
        }
        let statement = try database.prepare(sql, operation: "page messages")
        try statement.bind(conversationID.uuidString, at: 1)
        if let cursor = request.before {
            try statement.bind(cursor.ordinal, at: 2)
            try statement.bind(cursor.ordinal, at: 3)
            try statement.bind(cursor.id.uuidString, at: 4)
            try statement.bind(limit + 1, at: 5)
        } else {
            try statement.bind(limit + 1, at: 2)
        }

        var rows: [(ordinal: Int, message: ChatMessage)] = []
        while try statement.step() == SQLITE_ROW {
            rows.append((statement.int(18), try Self.decodeMessage(statement)))
        }
        let hasMore = rows.count > limit
        if hasMore { rows.removeLast() }
        let nextCursor = hasMore ? rows.last.map { MessageCursor(ordinal: $0.ordinal, id: $0.message.id) } : nil
        return MessagePage(fence: request.fence, items: rows.reversed().map(\.message), nextCursor: nextCursor, hasMore: hasMore)
    }

    public func conversation(id: UUID) throws -> Conversation? {
        try load().first { $0.id == id }
    }

    /// Capture the incarnation token and its matching conversation together.
    public func conversationWithIncarnation(id: UUID) throws -> (conversation: Conversation, recreationToken: UUID?)? {
        try database.transaction("load conversation incarnation") {
            guard let value = try load().first(where: { $0.id == id }) else { return nil }
            let row = try database.prepare("SELECT token FROM conversation_recreations WHERE id=?", operation: "load conversation incarnation")
            try row.bind(id.uuidString, at: 1)
            guard try row.step() == SQLITE_ROW else { return (value, nil) }
            guard let token = UUID(uuidString: row.text(0)) else { throw PersistenceError.corrupt(operation: "invalid conversation incarnation") }
            return (value, token)
        }
    }

    public func upsert(_ conversation: Conversation, expectedBinding: DirectConversationAgentBinding? = nil,
                       expectedOwnership: ConversationOwnershipExpectation? = nil,
                       bindingLease: ConversationBindingLease? = nil,
                       activityAt: Date = Date(),
                       replacingLoadedMessageIDs: Set<UUID>? = nil,
                       preserveUnloadedMessages: Bool = false,
                       recreationToken: UUID? = nil,
                       commit: ConversationCommitGuard = { try $0() }) throws {
        guard activityAt.timeIntervalSince1970.isFinite else {
            throw PersistenceError.invalidData(table: "conversation_read_state", row: "save", field: "timestamp")
        }
        if let bindingLease {
            // Keep the host and binding fences around the complete database
            // transaction, including the authoritative reads used to validate it.
            try commit {
                try bindingLease.withValidBinding {
                    try withUnreadObservationTransaction("upsert conversation") {
                        try upsertInTransaction(conversation, expectedBinding: expectedBinding, expectedOwnership: expectedOwnership,
                            bindingLease: bindingLease, activityAt: activityAt,
                            replacingLoadedMessageIDs: replacingLoadedMessageIDs, preserveUnloadedMessages: preserveUnloadedMessages, recreationToken: recreationToken)
                    }
                }
            }
        } else {
            try commit {
                // Revoke local permits before taking observation locks. Only
                // this conversation can change ownership in a targeted upsert.
                revokeOwnershipAffectedByUpsert(conversation)
                try withUnreadObservationTransaction("upsert conversation") {
                    try upsertInTransaction(conversation, expectedBinding: expectedBinding, expectedOwnership: expectedOwnership,
                        bindingLease: nil, activityAt: activityAt,
                        replacingLoadedMessageIDs: replacingLoadedMessageIDs, preserveUnloadedMessages: preserveUnloadedMessages, recreationToken: recreationToken)
                }
            }
        }
    }

    /// Append a reviewed prompt as one atomic transcript mutation. The full
    /// canonical snapshot and incarnation are compared inside the transaction;
    /// an intervening edit must not be overwritten by a stale browser.
    public func appendReviewedPrompt(_ messages: [ChatMessage], to expected: Conversation,
                                     recreationToken: UUID?, at date: Date = Date(),
                                     commit: ConversationCommitGuard = { try $0() }) throws -> Conversation {
        guard !messages.isEmpty, messages.count <= 1_000, date.timeIntervalSince1970.isFinite,
              messages.allSatisfy({ ($0.role == .user || $0.role == .assistant) && $0.deliveryStatus == .succeeded }),
              Set(messages.map(\.id)).count == messages.count,
              Set(expected.messages.map(\.id)).isDisjoint(with: messages.map(\.id)) else { throw CancellationError() }
        var updated = expected
        updated.messages.append(contentsOf: messages)
        updated.updatedAt = max(expected.updatedAt, date)
        DirectMessageAddressing.assignMissing(in: &updated)
        let replacement = updated
        try commit {
            try persistTargetedChange(replacement, expected: expected, activityAt: date,
                                      requireUniqueBinding: expected.agentBinding != nil, recreationToken: recreationToken)
        }
        return replacement
    }

    private func revokeOwnershipAffectedByUpsert(_ conversation: Conversation) {
        func affects(_ id: UUID, _ binding: DirectConversationAgentBinding, _ hiddenAt: Date?) -> Bool {
            if id == conversation.id {
                return conversation.agentBinding != binding || conversation.hiddenAt != hiddenAt
            }
            return conversation.agentBinding == binding
        }
        for lease in bindingLeases where affects(lease.conversationID, lease.binding, lease.legacyHiddenAt) { lease.close() }
        bindingLeases.removeAll { !$0.isActive }
        for observation in unreadObservations.compactMap(\.value)
            where affects(observation.conversationID, observation.binding, observation.legacyHiddenAt) { observation.close() }
    }

    private func upsertInTransaction(_ input: Conversation, expectedBinding: DirectConversationAgentBinding?,
                                     expectedOwnership: ConversationOwnershipExpectation?,
                                     bindingLease: ConversationBindingLease?, activityAt: Date,
                                     replacingLoadedMessageIDs: Set<UUID>?, preserveUnloadedMessages: Bool,
                                     recreationToken: UUID?) throws {
        guard !preserveUnloadedMessages || replacingLoadedMessageIDs != nil else {
            throw PersistenceError.corrupt(operation: "missing loaded message identifiers")
        }
        var values = try load()
        if let expectedOwnership {
            let current = values.first(where: { $0.id == input.id })
            switch expectedOwnership {
            case .absent:
                guard current == nil else { throw PersistenceError.conversationOwnershipChanged }
            case .present(let binding, let hiddenAt):
                guard let current, current.agentBinding == binding, current.hiddenAt == hiddenAt else {
                    throw PersistenceError.conversationOwnershipChanged
                }
            }
        }
        var conversation = input
        if let canonical = values.first(where: { $0.id == conversation.id }) {
            if preserveUnloadedMessages, let replacingLoadedMessageIDs {
                let suppliedIDs = Set(conversation.messages.map(\.id))
                let unseen = canonical.messages.filter { !replacingLoadedMessageIDs.contains($0.id) && !suppliedIDs.contains($0.id) }
                var unseenAddresses = Set(unseen.flatMap { message in
                    [message.shortAddress, canonical.messageAddressReservations[message.id.uuidString]].compactMap { $0 }
                })
                let knownIDs = Set(suppliedIDs.union(replacingLoadedMessageIDs).map(\.uuidString))
                unseenAddresses.formUnion(canonical.messageAddressReservations.compactMap { key, address in
                    knownIDs.contains(key) ? nil : address
                })
                if !unseenAddresses.isEmpty {
                    let canonicalIDs = Set(canonical.messages.map(\.id))
                    for message in conversation.messages where !canonicalIDs.contains(message.id) {
                        let candidates = [message.shortAddress, conversation.messageAddressReservations[message.id.uuidString]].compactMap { $0 }
                        guard candidates.allSatisfy({ !unseenAddresses.contains($0) }) else { throw PersistenceError.messageAddressConflict }
                    }
                }
                conversation.messages = unseen + conversation.messages
                conversation.messageAddressReservations.merge(canonical.messageAddressReservations) { _, saved in saved }
            }
            for row in conversation.messages.indices {
                guard let existing = canonical.messages.first(where: { $0.id == conversation.messages[row].id }) else { continue }
                // A stale window must not erase or renumber a canonical
                // address assigned by another writer after it was loaded.
                if let address = existing.shortAddress { conversation.messages[row].shortAddress = address }
                var remaining = existing.reactions.filter(Self.isNativeModelReaction)
                conversation.messages[row].reactions = conversation.messages[row].reactions.compactMap { reaction in
                    guard Self.isNativeModelReaction(reaction) else { return reaction }
                    guard let index = remaining.firstIndex(of: reaction) else { return nil }
                    return remaining.remove(at: index)
                } + remaining
            }
            for message in conversation.messages {
                guard let existing = canonical.messages.first(where: { $0.id == message.id }),
                      existing.externalChannelSource != nil else { continue }
                var old = existing, new = message
                old.reactions = []; new.reactions = []; old.shortAddress = nil; new.shortAddress = nil
                guard old == new else { throw CancellationError() }
            }
            for row in conversation.messages.indices {
                guard let existing = canonical.messages.first(where: { $0.id == conversation.messages[row].id }),
                      let previous = existing.externalChannelPublication else { continue }
                guard let incoming = conversation.messages[row].externalChannelPublication,
                      previous.samePublication(as: incoming), existing.matchesExternalPublication(previous),
                      conversation.messages[row].matchesExternalPublication(incoming) else { throw CancellationError() }
                // Ordinary turn saves may carry an old UI snapshot; only the
                // authoritative outbox projector can advance delivery evidence.
                conversation.messages[row].transcriptCards = existing.transcriptCards
            }
            if let replacingLoadedMessageIDs {
                let suppliedIDs = Set(conversation.messages.map(\.id))
                // A receipt may have arrived after the host captured even a
                // complete chat snapshot. Only a loaded row can be deleted by
                // that snapshot; never erase a newly projected external send.
                for message in canonical.messages where (message.externalChannelPublication != nil || message.externalChannelSource != nil)
                    && !suppliedIDs.contains(message.id) && !replacingLoadedMessageIDs.contains(message.id) {
                    let insertion = conversation.messages.firstIndex { $0.createdAt > message.createdAt }
                        ?? conversation.messages.endIndex
                    conversation.messages.insert(message, at: insertion)
                }
                conversation.messageAddressReservations.merge(canonical.messageAddressReservations) { _, saved in saved }
            }
        }
        if let expectedBinding {
            guard let current = values.first(where: { $0.id == conversation.id }),
                  current.agentBinding == expectedBinding, conversation.agentBinding == expectedBinding,
                  current.providerID == conversation.providerID, current.modelID == conversation.modelID,
                  current.reasoningEffort == conversation.reasoningEffort else { throw CancellationError() }
        }
        if let index = values.firstIndex(where: { $0.id == conversation.id }) { values[index] = conversation }
        else { values.append(conversation) }
        if let bindingLease {
            guard activityAt.timeIntervalSince1970.isFinite,
                  recreationToken == bindingLease.recreationToken,
                  expectedBinding == bindingLease.binding, conversation.id == bindingLease.conversationID,
                  conversation.agentBinding == bindingLease.binding, conversation.hiddenAt == bindingLease.legacyHiddenAt,
                  let owner = try uniqueBoundConversation(accountID: bindingLease.binding.accountID, agentID: bindingLease.binding.agentID),
                  owner.id == conversation.id, owner.hiddenAt == bindingLease.legacyHiddenAt else { throw CancellationError() }
        }
        try persistInTransaction(values, activityAt: activityAt, historicalImport: false, only: conversation.id, recreationToken: recreationToken)
    }

    /// Explicitly create a new incarnation of a deleted identity. Subsequent
    /// writes must carry its returned token; snapshots captured before deletion
    /// have no valid token and remain unable to overwrite the new history.
    public func recreateDeletedConversation(_ conversation: Conversation, activityAt: Date = Date()) throws -> UUID {
        guard activityAt.timeIntervalSince1970.isFinite else {
            throw PersistenceError.invalidData(table: "conversation_read_state", row: "recreate", field: "timestamp")
        }
        revokeOwnershipAffectedByUpsert(conversation)
        return try withUnreadObservationTransaction("recreate deleted conversation") {
            let check = try database.prepare("SELECT 1 FROM deleted_conversations WHERE id=? AND NOT EXISTS (SELECT 1 FROM conversation_recreations WHERE id=?) AND NOT EXISTS (SELECT 1 FROM conversations WHERE id=?)", operation: "check deleted conversation for recreation")
            for index: Int32 in 1...3 { try check.bind(conversation.id.uuidString, at: index) }
            guard try check.step() == SQLITE_ROW else { throw PersistenceError.conversationDeleted(conversation.id) }
            let token = UUID()
            let insert = try database.prepare("INSERT INTO conversation_recreations(id,token) VALUES(?,?)", operation: "create conversation incarnation")
            try insert.bind(conversation.id.uuidString, at: 1); try insert.bind(token.uuidString, at: 2); _ = try insert.step()
            var values = try load(); values.append(conversation)
            try persistInTransaction(values, activityAt: activityAt, historicalImport: false, only: conversation.id, recreationToken: token)
            return token
        }
    }

    private static func isNativeModelReaction(_ reaction: ChatReaction) -> Bool {
        reaction.actorID.hasPrefix("agent:") && UUID(uuidString: String(reaction.actorID.dropFirst(6))) != nil
    }

    public func delete(id: UUID, recreationToken: UUID? = nil) throws {
        // Revoke local permits before attempting the write, as with a general
        // save. A failed deletion may cancel a permit, but must not leave one
        // usable for an owner that a concurrent caller intended to remove.
        for lease in bindingLeases where lease.conversationID == id { lease.close() }
        bindingLeases.removeAll { !$0.isActive }
        for observation in unreadObservations.compactMap(\.value) where observation.conversationID == id {
            observation.close()
        }
        try withUnreadObservationTransaction("delete conversation") {
            let incarnation = try database.prepare("SELECT token FROM conversation_recreations WHERE id=?", operation: "check conversation incarnation before deletion")
            try incarnation.bind(id.uuidString, at: 1)
            if try incarnation.step() == SQLITE_ROW {
                guard let recreationToken, incarnation.text(0) == recreationToken.uuidString else {
                    throw PersistenceError.conversationDeleted(id)
                }
            } else if recreationToken != nil {
                throw PersistenceError.conversationDeleted(id)
            }
            // Record even a not-yet-persisted conversation: another instance
            // may already have captured a write for that exact identifier.
            let retire = try database.prepare("INSERT OR IGNORE INTO deleted_conversations(id) VALUES (?)", operation: "record deleted conversation")
            try retire.bind(id.uuidString, at: 1)
            _ = try retire.step()
            let revoke = try database.prepare("DELETE FROM conversation_recreations WHERE id=?", operation: "revoke conversation incarnation")
            try revoke.bind(id.uuidString, at: 1); _ = try revoke.step()
            let delete = try database.prepare("DELETE FROM conversations WHERE id = ?", operation: "delete conversation")
            try delete.bind(id.uuidString, at: 1)
            _ = try delete.step()
            // Search tables do not have foreign keys. Delete only this owner's
            // rows in the same transaction as the cascading conversation delete.
            for table in ["conversation_search", "message_search", "media_search", "media_search_fts"] {
                let clear = try database.prepare("DELETE FROM \(table) WHERE conversation_id = ?", operation: "delete conversation search documents")
                try clear.bind(id.uuidString, at: 1)
                _ = try clear.step()
            }
            // Do not mark an already-unready index ready merely by deleting a
            // conversation; preserve its readiness while advancing generation.
            try database.execute("UPDATE global_search_state SET generation = generation + 1 WHERE singleton = 1", operation: "publish conversation deletion")
        }
    }

    public func toggleModelReaction(expectedMessage: ChatMessage, emoji: String,
                                    bindingLease: ConversationBindingLease,
                                    commit: ConversationCommitGuard) throws -> DirectReactionMutation {
        guard bindingLeases.contains(where: { $0 === bindingLease }), bindingLease.legacyHiddenAt == nil,
              MessageReactionEmoji.isValid(emoji) else { throw CancellationError() }
        var result: DirectReactionMutation?
        try commit {
            guard result == nil else { throw CancellationError() }
            try bindingLease.withValidBinding {
                result = try database.transaction("toggle native model reaction") {
                    try requireCurrentIncarnation(conversationID: bindingLease.conversationID, token: bindingLease.recreationToken)
                    guard let owner = try uniqueBoundConversation(accountID: bindingLease.binding.accountID,
                        agentID: bindingLease.binding.agentID), owner.id == bindingLease.conversationID,
                          owner.hiddenAt == nil, let canonical = try conversation(id: owner.id),
                          DirectReactionDirectory(conversation: canonical, historyComplete: true).contains(expectedMessage.id),
                          let target = canonical.messages.first(where: { $0.id == expectedMessage.id }) else { throw CancellationError() }
                    var old = target, expected = expectedMessage
                    old.reactions = []; expected.reactions = []
                    guard old == expected else { throw CancellationError() }
                    var updated = target
                    let applied = updated.toggleReaction(emoji: emoji,
                        actorID: "agent:\(bindingLease.binding.agentID.uuidString)")
                    let statement = try database.prepare("UPDATE messages SET reactions_json = ? WHERE id = ? AND conversation_id = ?", operation: "save native model reaction")
                    try statement.bind(String(decoding: JSONEncoder().encode(updated.reactions), as: UTF8.self), at: 1)
                    try statement.bind(updated.id.uuidString, at: 2)
                    try statement.bind(owner.id.uuidString, at: 3)
                    _ = try statement.step()
                    guard database.changes == 1 else { throw CancellationError() }
                    return DirectReactionMutation(message: updated, applied: applied)
                }
            }
        }
        guard let result else { throw CancellationError() }
        return result
    }

    /// Native cancellation cleanup, not a publication grant. The host supplies
    /// its admitted run/approval IDs; this can only retire their unfinished rows
    /// in the original durable owner. It never writes a caller's chat snapshot,
    /// adds content, revives a lease, or redirects to another bound chat.
    public func retireActivityAcknowledgment(conversationID: UUID, runID: UUID,
                                             expectedBinding: DirectConversationAgentBinding,
                                             reviewIDs: Set<String>, recreationToken: UUID? = nil) throws -> Conversation? {
        var values = try load()
        guard let ci = values.firstIndex(where: { $0.id == conversationID }),
              values[ci].agentBinding == expectedBinding else { return nil }
        let before = values[ci]
        for mi in values[ci].messages.indices where values[ci].messages[mi].role == .assistant {
            if values[ci].messages[mi].id == runID,
               [.queued, .streaming].contains(values[ci].messages[mi].deliveryStatus) {
                values[ci].messages[mi].deliveryStatus = .cancelled
                values[ci].messages[mi].deliveryError = nil
                for ti in values[ci].messages[mi].toolActivities.indices
                where values[ci].messages[mi].toolActivities[ti].status == .running {
                    values[ci].messages[mi].toolActivities[ti].status = .failed
                    if values[ci].messages[mi].toolActivities[ti].result == nil {
                        values[ci].messages[mi].toolActivities[ti].result = "Cancelled"
                    }
                }
            }
            for ti in values[ci].messages[mi].transcriptCards.indices {
                let card = values[ci].messages[mi].transcriptCards[ti]
                guard case .autoReview(let review) = card.payload, reviewIDs.contains(review.reviewID),
                      [.waiting, .running].contains(card.lifecycle) else { continue }
                values[ci].messages[mi].transcriptCards[ti].lifecycle = .cancelled
            }
        }
        if values[ci] != before {
            try persistTargetedChange(values[ci], expected: before, activityAt: Date(), requireUniqueBinding: false, recreationToken: recreationToken)
        } else { try validateTargetedSnapshot(before, recreationToken: recreationToken, requireUniqueBinding: false) }
        return values[ci]
    }

    /// Append/update only the host's immutable activity entry IDs against the
    /// canonical history, without replacing a caller's paged or stale snapshot.
    /// The automation store is the outbox; this transaction never changes a
    /// schedule. Replays preserve message IDs, timestamps, reactions and unread.
    public func publishAutomationActivity(_ publication: AutomationActivityTranscriptPublication,
                                          expectedHiddenAt: Date?, activityAt: Date,
                                          recreationToken: UUID? = nil,
                                          expectedOwnerVersion: String? = nil,
                                          commit: ConversationCommitGuard = { try $0() }) throws -> Conversation {
        let card = publication.card
        guard !card.isAcknowledgment, card.entryID != publication.acknowledgmentID,
              publication.createdAt.timeIntervalSince1970.isFinite,
              (card.answer == nil) == (publication.answeredAt == nil),
              publication.answeredAt?.timeIntervalSince1970.isFinite ?? true,
              card.answer.map({ (card.isPaused ? [.resume, .stayPaused] : [.keep, .pause, .neverAsk]).contains($0) }) ?? true,
              let owner = try uniqueBoundConversation(accountID: card.binding.accountID, agentID: card.binding.agentID),
              owner.id == card.conversationID, owner.hiddenAt == expectedHiddenAt else { throw CancellationError() }
        var values = try load()
        guard let index = values.firstIndex(where: { $0.id == card.conversationID }) else { throw CancellationError() }
        let before = values[index]
        for message in publication.messages {
            // A UUID collision in another chat is not permission to move it.
            guard !values.contains(where: { $0.id != card.conversationID && $0.messages.contains(where: { $0.id == message.id }) }) else {
                throw CancellationError()
            }
            if let row = values[index].messages.firstIndex(where: { $0.id == message.id }) {
                let existing = values[index].messages[row]
                let unanswered = publication.promptMessage(answer: nil)
                guard existing.role == message.role, existing.text == message.text, existing.createdAt == message.createdAt,
                      existing.deliveryStatus == .succeeded, existing.deliveryError == nil,
                      existing.reasoningText.isEmpty, existing.toolActivities.isEmpty, existing.attachments.isEmpty,
                      existing.agentMessageSource == nil, existing.remoteAttachment == nil, existing.remoteImages == nil,
                      existing.imageGalleryLayout == nil, existing.replyToMessageID == nil,
                      existing.transcriptCards == message.transcriptCards
                        || (message.id == card.entryID && existing.transcriptCards == unanswered.transcriptCards) else {
                    throw CancellationError()
                }
                values[index].messages[row].transcriptCards = message.transcriptCards
            } else { values[index].messages.append(message) }
        }
        values[index].updatedAt = max(before.updatedAt, publication.createdAt, publication.answeredAt ?? publication.createdAt)
        DirectMessageAddressing.assignMissing(in: &values[index])
        // Only transcript fields change above; every durable owner/visibility
        // remains identical. Do not re-enter the caller's binding lease while
        // holding it through this synchronous SQL transaction.
        if values[index] != before {
            try commit { try withActivityRecoveryFence(expectedOwnerVersion) {
                try persistTargetedChange(values[index], expected: before, activityAt: activityAt, requireUniqueBinding: true,
                                          recreationToken: recreationToken, expectedOwnerVersion: expectedOwnerVersion)
            } }
        }
        else { try commit { try withActivityRecoveryFence(expectedOwnerVersion) {
            try validateTargetedSnapshot(before, recreationToken: recreationToken, requireUniqueBinding: true,
                                         expectedOwnerVersion: expectedOwnerVersion)
        } } }
        return values[index]
    }

    /// Outbox-to-transcript projection only. No network send, approval, source
    /// read or model wake can be caused by this data-only operation.
    public func publishExternalChannel(_ publication: ExternalChannelTranscriptPublication,
                                       expectedHiddenAt: Date?, activityAt: Date,
                                       recreationToken: UUID? = nil,
                                       commit: ConversationCommitGuard = { try $0() }) throws -> Conversation {
        guard publication.isValid, publication.route == .directConversation,
              let owner = try uniqueBoundConversation(accountID: publication.owner.accountID, agentID: publication.owner.agentID),
              owner.id == publication.conversationID, owner.hiddenAt == expectedHiddenAt else { throw CancellationError() }
        var values = try load()
        guard let index = values.firstIndex(where: { $0.id == publication.conversationID }),
              !values.contains(where: { $0.id != publication.conversationID && $0.messages.contains { $0.id == publication.deliveryID } }) else {
            throw CancellationError()
        }
        let before = values[index]
        if let row = values[index].messages.firstIndex(where: { $0.id == publication.deliveryID }) {
            let existing = values[index].messages[row]
            guard let previous = existing.externalChannelPublication, previous.samePublication(as: publication),
                  existing.matchesExternalPublication(previous) else { throw CancellationError() }
            if publication.shouldAdvance(from: previous) { values[index].messages[row].transcriptCards = [publication.transcriptCard] }
        } else {
            // Activity receipts survive native message deletion. An absent row
            // that was already published is not a failed append to repair.
            let receipt = try database.prepare("SELECT 1 FROM conversation_activity_receipts WHERE conversation_id=? AND message_id=?", operation: "check deleted external publication")
            try receipt.bind(publication.conversationID.uuidString, at: 1)
            try receipt.bind(publication.deliveryID.uuidString, at: 2)
            guard try receipt.step() != SQLITE_ROW else { throw CancellationError() }
            values[index].messages.append(publication.directMessage)
        }
        values[index].updatedAt = max(before.updatedAt, publication.queuedAt)
        DirectMessageAddressing.assignMissing(in: &values[index])
        if values[index] != before {
            try commit { try persistTargetedChange(values[index], expected: before, activityAt: activityAt, requireUniqueBinding: true, recreationToken: recreationToken) }
        }
        else { try commit { try validateTargetedSnapshot(before, recreationToken: recreationToken, requireUniqueBinding: true) } }
        return values[index]
    }

    /// Append an inert local note to the canonical transcript. The caller's
    /// account/persona/recipe fence is held through the transaction; the
    /// durable owner version and incarnation are checked again inside it.
    public func publishWorkflowNote(_ publication: WorkflowTranscriptNotePublication,
                                    recreationToken: UUID?, expectedOwnerVersion: String,
                                    commit: ConversationCommitGuard) throws -> Conversation {
        guard publication.isValid, !expectedOwnerVersion.isEmpty,
              let owner = try uniqueBoundConversation(accountID: publication.binding.accountID, agentID: publication.binding.agentID),
              owner.id == publication.conversationID, owner.hiddenAt == nil else { throw CancellationError() }
        var values = try load()
        guard let index = values.firstIndex(where: { $0.id == publication.conversationID }),
              !values.contains(where: { $0.id != publication.conversationID && $0.messages.contains { $0.id == publication.id } }) else {
            throw CancellationError()
        }
        let before = values[index], message = publication.message
        if let existing = before.messages.first(where: { $0.id == publication.id }) {
            var normalized = existing
            normalized.reactions = []; normalized.shortAddress = nil
            guard normalized.transcriptCards.count == 1,
                  abs(normalized.createdAt.timeIntervalSince(message.createdAt)) < 0.001,
                  abs(normalized.transcriptCards[0].createdAt.timeIntervalSince(message.transcriptCards[0].createdAt)) < 0.001,
                  abs(normalized.transcriptCards[0].updatedAt.timeIntervalSince(message.transcriptCards[0].updatedAt)) < 0.001 else {
                throw CancellationError()
            }
            // SQLite's Unix-epoch conversion can round Date by a fraction of a
            // microsecond. Preserve strict content/identity comparison while
            // allowing the same durable timestamp to round-trip.
            normalized.createdAt = message.createdAt
            normalized.transcriptCards[0].createdAt = message.transcriptCards[0].createdAt
            normalized.transcriptCards[0].updatedAt = message.transcriptCards[0].updatedAt
            guard normalized == message else { throw CancellationError() }
            try commit { try withActivityRecoveryFence(expectedOwnerVersion) {
                try validateTargetedSnapshot(before, recreationToken: recreationToken, requireUniqueBinding: true,
                                             expectedOwnerVersion: expectedOwnerVersion)
            } }
        } else {
            values[index].messages.append(message)
            values[index].updatedAt = max(before.updatedAt, publication.createdAt)
            try commit { try withActivityRecoveryFence(expectedOwnerVersion) {
                try persistTargetedChange(values[index], expected: before, activityAt: publication.createdAt,
                    requireUniqueBinding: true, recreationToken: recreationToken, expectedOwnerVersion: expectedOwnerVersion,
                    noteReceipt: publication.id)
            } }
        }
        return values[index]
    }

    public func save(_ values: [Conversation], activityAt: Date = Date(), historicalImport: Bool = false) throws {
        guard activityAt.timeIntervalSince1970.isFinite else {
            throw PersistenceError.invalidData(table: "conversation_read_state", row: "save", field: "timestamp")
        }
        // Revoke before the transaction: a failed save may conservatively cancel
        // a proposal, but must never leave a stale ownership permit usable.
        for lease in bindingLeases {
            let matches = values.filter { $0.agentBinding == lease.binding }
            if matches.count != 1 || matches.first?.id != lease.conversationID
                || matches.first?.hiddenAt != lease.legacyHiddenAt { lease.close() }
        }
        bindingLeases.removeAll { !$0.isActive }
        for observation in unreadObservations.compactMap(\.value) {
            let matches = values.filter { $0.agentBinding == observation.binding }
            if matches.count != 1 || matches.first?.id != observation.conversationID
                || matches.first?.hiddenAt != observation.legacyHiddenAt { observation.close() }
        }
        try persist(values, activityAt: activityAt, historicalImport: historicalImport)
    }

    /// Storage-only commit for a canonical mutation that cannot change binding
    /// or visibility. General saves must revoke ownership leases before entry.
    private func persist(_ values: [Conversation], activityAt: Date, historicalImport: Bool) throws {
        guard activityAt.timeIntervalSince1970.isFinite else {
            throw PersistenceError.invalidData(table: "conversation_read_state", row: "save", field: "timestamp")
        }
        try withUnreadObservationTransaction("save conversations") {
            try persistInTransaction(values, activityAt: activityAt, historicalImport: historicalImport, only: nil)
        }
    }

    /// Canonical background mutations may have been prepared before the host
    /// commit fence. Compare the entire original target inside the transaction,
    /// then write only that target against a freshly loaded authority view.
    private func persistTargetedChange(_ updated: Conversation, expected: Conversation,
                                       activityAt: Date, requireUniqueBinding: Bool, recreationToken: UUID? = nil,
                                       expectedOwnerVersion: String? = nil, noteReceipt: UUID? = nil) throws {
        guard updated.id == expected.id, activityAt.timeIntervalSince1970.isFinite else { throw CancellationError() }
        try withUnreadObservationTransaction("save canonical conversation mutation") {
            var values = try load()
            try requireCurrentIncarnation(conversationID: expected.id, token: recreationToken)
            try requireOwnerVersion(expectedOwnerVersion, binding: expected.agentBinding)
            guard let index = values.firstIndex(where: { $0.id == expected.id }), values[index] == expected else {
                throw CancellationError()
            }
            if requireUniqueBinding {
                guard let binding = expected.agentBinding,
                      values.filter({ $0.agentBinding == binding }).map(\.id) == [expected.id] else {
                    throw CancellationError()
                }
            }
            if let noteReceipt {
                // Reuse the durable per-conversation receipt journal so a
                // deleted note cannot be silently recreated by a retry.
                let exists = try database.prepare("SELECT 1 FROM conversation_activity_receipts WHERE message_id=? LIMIT 1", operation: "check workflow note receipt")
                try exists.bind(noteReceipt.uuidString, at: 1)
                guard try exists.step() != SQLITE_ROW else { throw CancellationError() }
                let receipt = try database.prepare("INSERT INTO conversation_activity_receipts(conversation_id,message_id,activity_at) VALUES(?,?,?)", operation: "record workflow note receipt")
                try receipt.bind(expected.id.uuidString, at: 1); try receipt.bind(noteReceipt.uuidString, at: 2)
                try receipt.bind(activityAt.timeIntervalSince1970, at: 3); _ = try receipt.step()
            }
            values[index] = updated
            try persistInTransaction(values, activityAt: activityAt, historicalImport: false, only: updated.id, recreationToken: recreationToken)
        }
    }

    func requireCurrentIncarnation(conversationID: UUID, token: UUID?) throws {
        let row = try database.prepare("SELECT r.token FROM conversations c LEFT JOIN conversation_recreations r ON r.id=c.id WHERE c.id=?", operation: "verify conversation incarnation")
        try row.bind(conversationID.uuidString, at: 1)
        guard try row.step() == SQLITE_ROW else { throw CancellationError() }
        let raw = row.text(0)
        guard raw == (token?.uuidString ?? "") else { throw CancellationError() }
    }

    private func validateTargetedSnapshot(_ expected: Conversation, recreationToken: UUID?, requireUniqueBinding: Bool,
                                          expectedOwnerVersion: String? = nil) throws {
        try database.transaction("validate canonical conversation") {
            try requireCurrentIncarnation(conversationID: expected.id, token: recreationToken)
            try requireOwnerVersion(expectedOwnerVersion, binding: expected.agentBinding)
            let values = try load()
            guard values.first(where: { $0.id == expected.id }) == expected else { throw CancellationError() }
            if requireUniqueBinding {
                guard let binding = expected.agentBinding,
                      values.filter({ $0.agentBinding == binding }).map(\.id) == [expected.id] else { throw CancellationError() }
            }
        }
    }

    private func withActivityRecoveryFence<T>(_ ownerVersion: String?, _ operation: () throws -> T) throws -> T {
        guard ownerVersion != nil else { return try operation() }
        let url = URL(fileURLWithPath: database.path)
        return try ConversationRecovery.withSharedRecoveryLock(databaseURL: url) {
            guard (try? ConversationDatabaseIdentity.capture(url)) == observationDatabaseIdentity else { throw CancellationError() }
            return try operation()
        }
    }

    /// `values` is the authoritative view used for cross-conversation
    /// validation. A targeted upsert writes just its own conversation.
    private func persistInTransaction(_ values: [Conversation], activityAt: Date, historicalImport: Bool,
                                      only targetID: UUID?, recreationToken: UUID? = nil) throws {
        let retired = try database.prepare("SELECT r.token FROM deleted_conversations d LEFT JOIN conversation_recreations r ON r.id=d.id WHERE d.id=?", operation: "check deleted conversation")
        for value in values where targetID == nil || targetID == value.id {
            try retired.bind(value.id.uuidString, at: 1)
            if try retired.step() == SQLITE_ROW {
                guard targetID == value.id, let recreationToken, retired.text(0) == recreationToken.uuidString else {
                    throw PersistenceError.conversationDeleted(value.id)
                }
            } else if targetID == value.id, recreationToken != nil {
                throw PersistenceError.conversationDeleted(value.id)
            }
            retired.reset()
        }
        if targetID == nil {
            let keep = Set(values.map { $0.id.uuidString })
            let existing = try database.prepare("SELECT id FROM conversations", operation: "list conversations for pruning")
            var remove: [String] = []
            while try existing.step() == SQLITE_ROW { let id = existing.text(0); if !keep.contains(id) { remove.append(id) } }
            let delete = try database.prepare("DELETE FROM conversations WHERE id = ?", operation: "delete conversation")
            for id in remove { try delete.bind(id, at: 1); _ = try delete.step(); delete.reset() }
        }
            let upsert = try database.prepare("INSERT INTO conversations(id,title,provider_id,model_id,updated_at,hidden_at,reasoning_effort,message_addresses_json,agent_binding_json) VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title,provider_id=excluded.provider_id,model_id=excluded.model_id,updated_at=excluded.updated_at,hidden_at=excluded.hidden_at,reasoning_effort=excluded.reasoning_effort,message_addresses_json=excluded.message_addresses_json,agent_binding_json=excluded.agent_binding_json", operation: "upsert conversation")
            let loadNextOrdinal = try database.prepare("SELECT next_message_ordinal FROM conversations WHERE id = ?", operation: "load next message ordinal")
            let storeNextOrdinal = try database.prepare("UPDATE conversations SET next_message_ordinal = ? WHERE id = ?", operation: "store next message ordinal")
            let existingOrdinals = try database.prepare("SELECT id, ordinal FROM messages WHERE conversation_id = ? ORDER BY ordinal", operation: "load stable message ordinals")
            let existingExternal = try database.prepare("SELECT id, role, text, created_at, attachments_json, delivery_status, delivery_error, reasoning_text, tool_activities_json, reply_to_message_id, reactions_json, transcript_cards_json, short_address, agent_message_source_json, remote_attachment_json, remote_images_json, image_gallery_layout_json, external_channel_source_json FROM messages WHERE conversation_id = ? AND external_channel_source_json != 'null'", operation: "preserve external channel source")
            let clearMessages = try database.prepare("DELETE FROM messages WHERE conversation_id = ?", operation: "replace messages")
            let insertMessage = try database.prepare("INSERT INTO messages(id,conversation_id,ordinal,role,text,created_at,attachments_json,delivery_status,delivery_error,reasoning_text,tool_activities_json,reply_to_message_id,reactions_json,transcript_cards_json,short_address,agent_message_source_json,remote_attachment_json,remote_images_json,image_gallery_layout_json,external_channel_source_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", operation: "insert message")
            let clearSearch = try database.prepare("DELETE FROM conversation_search WHERE conversation_id = ?", operation: "replace search document")
            let insertSearch = try database.prepare("INSERT INTO conversation_search(conversation_id,content) VALUES(?,?)", operation: "index conversation")
            let clearMessageSearch = try database.prepare("DELETE FROM message_search WHERE conversation_id = ?", operation: "replace message search documents")
            let insertMessageSearch = try database.prepare("INSERT INTO message_search(conversation_id,message_id,role,timestamp,body) VALUES(?,?,?,?,?)", operation: "index message")
            let clearMediaSearch = try database.prepare("DELETE FROM media_search WHERE conversation_id = ?", operation: "replace media search documents")
            let insertMediaSearch = try database.prepare("INSERT INTO media_search(conversation_id,message_id,attachment_id,name,mime_type,kind,timestamp,width,height) VALUES(?,?,?,?,?,?,?,?,?)", operation: "index attachment")
            let clearMediaFTS = try database.prepare("DELETE FROM media_search_fts WHERE conversation_id = ?", operation: "replace media full-text documents")
            let insertMediaFTS = try database.prepare("INSERT INTO media_search_fts(conversation_id,message_id,attachment_id,content) VALUES(?,?,?,?)", operation: "full-text index attachment")
            if targetID == nil {
                try database.execute("UPDATE global_search_state SET ready = 0 WHERE singleton = 1", operation: "mark global search update in progress")
            }
            for conversation in values where targetID == nil || conversation.id == targetID {
                try existingExternal.bind(conversation.id.uuidString, at: 1)
                while try existingExternal.step() == SQLITE_ROW {
                    var old = try Self.decodeMessage(existingExternal)
                    guard var proposed = conversation.messages.first(where: { $0.id == old.id }) else { continue }
                    old.reactions = []; proposed.reactions = []; old.shortAddress = nil; proposed.shortAddress = nil
                    guard old == proposed else { throw CancellationError() }
                }
                existingExternal.reset()
                let oldOwner = try unreadBinding(conversation.id)
                try upsert.bind(conversation.id.uuidString, at: 1); try upsert.bind(conversation.title, at: 2); try upsert.bind(conversation.providerID.rawValue, at: 3); try upsert.bind(conversation.modelID.rawValue, at: 4); try upsert.bind(conversation.updatedAt.timeIntervalSince1970, at: 5); try upsert.bind(conversation.hiddenAt?.timeIntervalSince1970 ?? 0, at: 6); try upsert.bind(conversation.reasoningEffort.rawValue, at: 7); try upsert.bind(String(decoding: JSONEncoder().encode(conversation.messageAddressReservations), as: UTF8.self), at: 8)
                try upsert.bind(String(decoding: JSONEncoder().encode(conversation.agentBinding), as: UTF8.self), at: 9)
                _ = try upsert.step(); upsert.reset()
                try loadNextOrdinal.bind(conversation.id.uuidString, at: 1)
                guard try loadNextOrdinal.step() == SQLITE_ROW else {
                    throw PersistenceError.corrupt(operation: "load next message ordinal")
                }
                var nextOrdinal = loadNextOrdinal.int(0)
                loadNextOrdinal.reset()
                try existingOrdinals.bind(conversation.id.uuidString, at: 1)
                var ordinalByMessageID: [UUID: Int] = [:]
                while try existingOrdinals.step() == SQLITE_ROW {
                    if let messageID = UUID(uuidString: existingOrdinals.text(0)) {
                        let ordinal = existingOrdinals.int(1)
                        ordinalByMessageID[messageID] = ordinal
                        nextOrdinal = max(nextOrdinal, ordinal + 1)
                    }
                }
                existingOrdinals.reset()
                try clearMessages.bind(conversation.id.uuidString, at: 1); _ = try clearMessages.step(); clearMessages.reset()
                try clearMessageSearch.bind(conversation.id.uuidString, at: 1); _ = try clearMessageSearch.step(); clearMessageSearch.reset()
                try clearMediaSearch.bind(conversation.id.uuidString, at: 1); _ = try clearMediaSearch.step(); clearMediaSearch.reset()
                try clearMediaFTS.bind(conversation.id.uuidString, at: 1); _ = try clearMediaFTS.step(); clearMediaFTS.reset()
                for message in conversation.messages {
                    guard message.hasValidExternalChannelSource,
                          message.externalChannelSource.map({ $0.owner == conversation.agentBinding
                              && $0.conversationID == conversation.id
                              && values.filter { $0.agentBinding == conversation.agentBinding }.count == 1 }) ?? true else {
                        throw PersistenceError.invalidData(table: "messages", row: message.id.uuidString, field: "external_channel_source_json")
                    }
                    guard message.agentMessageSource == nil || message.role == .assistant else { throw PersistenceError.invalidData(table: "messages", row: message.id.uuidString, field: "agent_message_source_json") }
                    guard message.imageGalleryLayout == nil || message.imageGalleryLayout?.matches(attachments: message.attachments, remoteGallery: message.remoteImages) == true else {
                        throw PersistenceError.invalidData(table: "messages", row: message.id.uuidString, field: "image_gallery_layout_json")
                    }
                    let ordinal: Int
                    if let stableOrdinal = ordinalByMessageID[message.id] {
                        ordinal = stableOrdinal
                    } else {
                        ordinal = nextOrdinal
                        nextOrdinal += 1
                    }
                    let attachments = try JSONEncoder().encode(message.attachments)
                    let activities = try JSONEncoder().encode(message.toolActivities)
                    let reactions = try JSONEncoder().encode(message.reactions)
                    let transcriptCards = try JSONEncoder().encode(message.transcriptCards)
                    try insertMessage.bind(message.id.uuidString, at: 1); try insertMessage.bind(conversation.id.uuidString, at: 2); try insertMessage.bind(ordinal, at: 3); try insertMessage.bind(message.role.rawValue, at: 4); try insertMessage.bind(message.text, at: 5); try insertMessage.bind(message.createdAt.timeIntervalSince1970, at: 6); try insertMessage.bind(String(decoding: attachments, as: UTF8.self), at: 7); try insertMessage.bind(message.deliveryStatus.rawValue, at: 8); try insertMessage.bind(message.deliveryError ?? "", at: 9); try insertMessage.bind(message.reasoningText, at: 10); try insertMessage.bind(String(decoding: activities, as: UTF8.self), at: 11); try insertMessage.bind(message.replyToMessageID?.uuidString ?? "", at: 12); try insertMessage.bind(String(decoding: reactions, as: UTF8.self), at: 13); try insertMessage.bind(String(decoding: transcriptCards, as: UTF8.self), at: 14); try insertMessage.bind(message.shortAddress ?? "", at: 15); try insertMessage.bind(String(decoding: JSONEncoder().encode(message.agentMessageSource), as: UTF8.self), at: 16); try insertMessage.bind(String(decoding: JSONEncoder().encode(message.remoteAttachment), as: UTF8.self), at: 17); try insertMessage.bind(String(decoding: JSONEncoder().encode(message.remoteImages), as: UTF8.self), at: 18); try insertMessage.bind(String(decoding: JSONEncoder().encode(message.imageGalleryLayout), as: UTF8.self), at: 19); try insertMessage.bind(String(decoding: JSONEncoder().encode(message.externalChannelSource), as: UTF8.self), at: 20); _ = try insertMessage.step(); insertMessage.reset()
                    try insertMessageSearch.bind(conversation.id.uuidString, at: 1); try insertMessageSearch.bind(message.id.uuidString, at: 2); try insertMessageSearch.bind(message.role.rawValue, at: 3); try insertMessageSearch.bind(message.createdAt.timeIntervalSince1970, at: 4); try insertMessageSearch.bind(GlobalSearchQuery.boundedBody(message.text), at: 5); _ = try insertMessageSearch.step(); insertMessageSearch.reset()
                    var indexedAttachmentIDs: Set<String> = []
                    for attachment in message.attachments where indexedAttachmentIDs.insert(attachment.id).inserted {
                        try insertMediaSearch.bind(conversation.id.uuidString, at: 1); try insertMediaSearch.bind(message.id.uuidString, at: 2); try insertMediaSearch.bind(attachment.id, at: 3); try insertMediaSearch.bind(attachment.filename, at: 4); try insertMediaSearch.bind(attachment.mimeType, at: 5); try insertMediaSearch.bind(attachment.kind.rawValue, at: 6); try insertMediaSearch.bind(attachment.createdAt.timeIntervalSince1970, at: 7); try insertMediaSearch.bind(0, at: 8); try insertMediaSearch.bind(0, at: 9); _ = try insertMediaSearch.step(); insertMediaSearch.reset()
                        try insertMediaFTS.bind(conversation.id.uuidString, at: 1); try insertMediaFTS.bind(message.id.uuidString, at: 2); try insertMediaFTS.bind(attachment.id, at: 3); try insertMediaFTS.bind(attachment.filename + " " + attachment.mimeType + " " + attachment.kind.rawValue, at: 4); _ = try insertMediaFTS.step(); insertMediaFTS.reset()
                    }
                }
                try storeNextOrdinal.bind(nextOrdinal, at: 1); try storeNextOrdinal.bind(conversation.id.uuidString, at: 2); _ = try storeNextOrdinal.step(); storeNextOrdinal.reset()
                try clearSearch.bind(conversation.id.uuidString, at: 1); _ = try clearSearch.step(); clearSearch.reset()
                try insertSearch.bind(conversation.id.uuidString, at: 1); try insertSearch.bind(([conversation.title] + conversation.messages.map(\.text)).joined(separator: "\n"), at: 2); _ = try insertSearch.step(); insertSearch.reset()
                try recordSavedConversationActivity(conversation, previousBinding: oldOwner.binding,
                    existed: oldOwner.exists, previousMessageIDs: Set(ordinalByMessageID.keys),
                    at: activityAt, historicalImport: historicalImport)
            }
            try database.execute("DELETE FROM message_search WHERE conversation_id NOT IN (SELECT id FROM conversations)", operation: "prune message search documents")
            try database.execute("DELETE FROM media_search WHERE conversation_id NOT IN (SELECT id FROM conversations)", operation: "prune media search documents")
            try database.execute("DELETE FROM media_search_fts WHERE conversation_id NOT IN (SELECT id FROM conversations)", operation: "prune media full-text documents")
            let publish = targetID == nil
                ? "UPDATE global_search_state SET ready = 1, generation = generation + 1 WHERE singleton = 1"
                : "UPDATE global_search_state SET generation = generation + 1 WHERE singleton = 1"
            try database.execute(publish, operation: "publish global search update")
    }

    public func globalSearchReadiness() throws -> GlobalSearchIndexReadiness {
        let statement = try database.prepare("SELECT ready FROM global_search_state WHERE singleton = 1", operation: "read global search readiness")
        guard try statement.step() == SQLITE_ROW else { return .notReady }
        return statement.int(0) == 1 ? .ready : .notReady
    }

    public func searchMessages(_ query: String, includeHidden: Bool = false, visibility: [ConversationVisibilityOverride] = []) throws -> [GlobalMessageSearchHit] {
        guard try globalSearchReadiness() == .ready else { throw PersistenceError.recoveryRequired("global message index is not ready") }
        let match = GlobalSearchQuery.fts(query)
        guard !match.isEmpty else { return [] }
        let hiddenClause = includeHidden ? "" : try visibilityClause(visibility)
        let sql = """
        WITH matched AS (
          SELECT ms.conversation_id, ms.message_id, ms.role, ms.timestamp, ms.body, c.title,
                 bm25(message_search) AS score
          FROM message_search ms JOIN conversations c ON c.id = ms.conversation_id
          WHERE message_search MATCH ? \(hiddenClause)
        ), capped AS (
          SELECT *, ROW_NUMBER() OVER (PARTITION BY conversation_id ORDER BY score ASC, timestamp DESC, message_id DESC) AS conversation_rank
          FROM matched
        )
        SELECT conversation_id,message_id,role,timestamp,body,title FROM capped
        WHERE conversation_rank <= ?
        ORDER BY score ASC,timestamp DESC,message_id DESC LIMIT ?
        """
        let statement = try database.prepare(sql, operation: "global message search")
        try statement.bind(match, at: 1)
        try statement.bind(GlobalSearchLimits.maximumPerConversation, at: 2)
        try statement.bind(GlobalSearchLimits.maximumResults, at: 3)
        let terms = GlobalSearchQuery.terms(query)
        var result: [GlobalMessageSearchHit] = []
        while try statement.step() == SQLITE_ROW {
            guard let conversationID = UUID(uuidString: statement.text(0)),
                  let messageID = UUID(uuidString: statement.text(1)),
                  let role = MessageRole(rawValue: statement.text(2)) else {
                throw PersistenceError.corrupt(operation: "decode global message search hit")
            }
            result.append(.init(conversationID: conversationID, messageID: messageID, role: role,
                                timestamp: Date(timeIntervalSince1970: statement.double(3)),
                                snippet: GlobalSearchQuery.snippet(body: statement.text(4), terms: terms),
                                conversationTitle: statement.text(5)))
        }
        return result
    }

    /// Bounded scan of authoritative rows used only when the derived FTS index
    /// is missing, not ready, corrupt, or rejects a query.
    public func linearMessageSearch(_ query: String, includeHidden: Bool = false, visibility: [ConversationVisibilityOverride] = []) throws -> [GlobalMessageSearchHit] {
        let terms = GlobalSearchQuery.terms(query).map { $0.lowercased() }
        guard !terms.isEmpty else { return [] }
        let hiddenClause = includeHidden ? "" : try visibilityClause(visibility)
        let statement = try database.prepare("SELECT m.conversation_id,m.id,m.role,m.created_at,m.text,c.title FROM messages m JOIN conversations c ON c.id=m.conversation_id WHERE m.conversation_id IN (SELECT c.id FROM conversations c WHERE 1=1 \(hiddenClause) ORDER BY c.updated_at DESC,c.id DESC LIMIT ?) \(hiddenClause) ORDER BY m.created_at DESC,m.id DESC LIMIT ?", operation: "bounded linear message search")
        try statement.bind(GlobalSearchLimits.maximumFallbackConversations, at: 1)
        try statement.bind(GlobalSearchLimits.maximumFallbackMessages, at: 2)
        var perConversation: [UUID: Int] = [:]
        var result: [GlobalMessageSearchHit] = []
        while try statement.step() == SQLITE_ROW, result.count < GlobalSearchLimits.maximumResults {
            guard let conversationID = UUID(uuidString: statement.text(0)), let messageID = UUID(uuidString: statement.text(1)), let role = MessageRole(rawValue: statement.text(2)) else { continue }
            guard perConversation[conversationID, default: 0] < GlobalSearchLimits.maximumPerConversation else { continue }
            let body = GlobalSearchQuery.boundedBody(statement.text(4))
            let lower = body.lowercased()
            guard terms.allSatisfy({ lower.contains($0) }) else { continue }
            perConversation[conversationID, default: 0] += 1
            result.append(.init(conversationID: conversationID, messageID: messageID, role: role,
                                timestamp: Date(timeIntervalSince1970: statement.double(3)),
                                snippet: GlobalSearchQuery.snippet(body: body, terms: terms),
                                conversationTitle: statement.text(5)))
        }
        return result
    }

    public func searchMedia(_ query: String, includeHidden: Bool = false, visibility: [ConversationVisibilityOverride] = []) throws -> [GlobalMediaSearchHit] {
        guard try globalSearchReadiness() == .ready else { throw PersistenceError.recoveryRequired("global media index is not ready") }
        let terms = GlobalSearchQuery.terms(query)
        let hiddenClause = includeHidden ? "" : try visibilityClause(visibility)
        let from: String
        let predicate: String
        if terms.isEmpty {
            from = "media_search ms JOIN conversations c ON c.id=ms.conversation_id"
            predicate = "1=1"
        } else {
            from = "media_search_fts mf JOIN media_search ms ON ms.conversation_id=mf.conversation_id AND ms.message_id=mf.message_id AND ms.attachment_id=mf.attachment_id JOIN conversations c ON c.id=ms.conversation_id"
            predicate = "media_search_fts MATCH ?"
        }
        let sql = """
        WITH matched AS (
          SELECT ms.conversation_id,ms.message_id,ms.attachment_id,ms.name,ms.mime_type,ms.kind,ms.timestamp,ms.width,ms.height,c.title
          FROM \(from) WHERE \(predicate) \(hiddenClause)
        ), capped AS (
          SELECT *,ROW_NUMBER() OVER (PARTITION BY conversation_id ORDER BY timestamp DESC,message_id DESC,attachment_id ASC) AS conversation_rank FROM matched
        )
        SELECT conversation_id,message_id,attachment_id,name,mime_type,kind,timestamp,width,height,title FROM capped
        WHERE conversation_rank <= ? ORDER BY timestamp DESC,message_id DESC,attachment_id ASC LIMIT ?
        """
        let statement = try database.prepare(sql, operation: "global media search")
        var binding: Int32 = 1
        if !terms.isEmpty { try statement.bind(GlobalSearchQuery.fts(query), at: binding); binding += 1 }
        try statement.bind(GlobalSearchLimits.maximumPerConversation, at: binding); binding += 1
        try statement.bind(GlobalSearchLimits.maximumResults, at: binding)
        var result: [GlobalMediaSearchHit] = []
        while try statement.step() == SQLITE_ROW {
            guard let conversationID = UUID(uuidString: statement.text(0)), let messageID = UUID(uuidString: statement.text(1)), let kind = AttachmentKind(rawValue: statement.text(5)) else { throw PersistenceError.corrupt(operation: "decode global media search hit") }
            let width = statement.int(7), height = statement.int(8)
            result.append(.init(conversationID: conversationID, messageID: messageID, attachmentID: statement.text(2),
                                name: statement.text(3), mimeType: statement.text(4), kind: kind,
                                timestamp: Date(timeIntervalSince1970: statement.double(6)),
                                width: width > 0 ? width : nil, height: height > 0 ? height : nil,
                                conversationTitle: statement.text(9)))
        }
        return result
    }

    /// Validate host-projected overrides against the current durable bindings.
    /// Callers select the active account's overrides before invoking this API.
    public func resolvedConversationVisibility(_ overrides: [ConversationVisibilityOverride]) throws -> [UUID: Bool] {
        var values: [UUID: Bool] = [:]
        let row = try database.prepare("SELECT agent_binding_json FROM conversations WHERE id = ?", operation: "validate search visibility binding")
        for value in overrides {
            try row.bind(value.conversationID.uuidString, at: 1)
            if try row.step() == SQLITE_ROW {
                let binding: DirectConversationAgentBinding? = try Self.decodeJSON(row.text(0), table: "conversations", row: value.conversationID.uuidString, field: "agent_binding_json")
                if binding == value.binding, values[value.conversationID] == nil { values[value.conversationID] = value.hidden }
            }
            row.reset()
        }
        return values
    }

    private func visibilityClause(_ overrides: [ConversationVisibilityOverride]) throws -> String {
        // Filtering occurs before ranking/limits. Only typed UUID literals enter
        // this SQL fragment, never account identifiers or model-supplied text.
        let values = try resolvedConversationVisibility(overrides)
        let hidden = values.filter { $0.value }.keys.sorted { $0.uuidString < $1.uuidString }
        let shown = values.filter { !$0.value }.keys.sorted { $0.uuidString < $1.uuidString }
        func literals(_ ids: [UUID]) -> String { ids.map { "'\($0.uuidString)'" }.joined(separator: ",") }
        let exclude = hidden.isEmpty ? "" : " AND c.id NOT IN (\(literals(hidden)))"
        let include = shown.isEmpty ? "" : " OR c.id IN (\(literals(shown)))"
        return "AND ((c.hidden_at = 0\(exclude))\(include))"
    }

    public func search(_ query: String, limit: Int = 50, includeHidden: Bool = true,
                       visibility: [ConversationVisibilityOverride] = []) throws -> [Conversation] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }.joined(separator: " AND ")
        guard !terms.isEmpty else {
            return try load().filter { includeHidden || !ConversationVisibilityOverride.isHidden($0, overrides: visibility) }
        }
        let hiddenClause = includeHidden ? "" : try visibilityClause(visibility)
        let statement = try database.prepare("SELECT conversation_id FROM conversation_search JOIN conversations c ON c.id = conversation_id WHERE conversation_search MATCH ? \(hiddenClause) ORDER BY rank LIMIT ?", operation: "search conversations")
        try statement.bind(terms, at: 1); try statement.bind(max(1, limit), at: 2)
        var ids: [String] = []
        while try statement.step() == SQLITE_ROW { ids.append(statement.text(0)) }
        let byID = Dictionary(uniqueKeysWithValues: try load().map { ($0.id.uuidString, $0) })
        return ids.compactMap { byID[$0] }
    }

    public func rebuildSearchIndex() throws -> PersistenceRecoveryReport {
        try ConversationRecovery.manualRebuild(database: database)
    }

    static func migrate(_ database: SQLiteDatabase) throws {
        do {
            try database.execute("CREATE TABLE IF NOT EXISTS schema_version(singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL)", operation: "create schema version")
            try database.execute("INSERT OR IGNORE INTO schema_version(singleton,version) VALUES(1,0)", operation: "seed schema version")
            let version = try schemaVersionSync(database)
            guard version <= Self.currentSchemaVersion else { throw PersistenceError.migration(version: version, message: "database is newer than this app") }
            if version < 1 {
                try database.transaction("migration 1") {
                    try database.execute("CREATE TABLE conversations(id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, provider_id TEXT NOT NULL, model_id TEXT NOT NULL, updated_at REAL NOT NULL) STRICT", operation: "migration 1 conversations")
                    try database.execute("CREATE TABLE messages(id TEXT PRIMARY KEY NOT NULL, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, role TEXT NOT NULL CHECK(role IN ('system','user','assistant','tool')), text TEXT NOT NULL, created_at REAL NOT NULL, UNIQUE(conversation_id,ordinal)) STRICT", operation: "migration 1 messages")
                    try database.execute("CREATE INDEX idx_conversations_updated_at ON conversations(updated_at DESC)", operation: "migration 1 conversation index")
                    try database.execute("CREATE INDEX idx_messages_conversation_ordinal ON messages(conversation_id,ordinal)", operation: "migration 1 message index")
                    try database.execute("CREATE VIRTUAL TABLE conversation_search USING fts5(conversation_id UNINDEXED, content, tokenize='unicode61')", operation: "migration 1 search index")
                    try database.execute("UPDATE schema_version SET version=1 WHERE singleton=1", operation: "finish migration 1")
                }
            }
            if version < 2 {
                try database.transaction("migration 2") {
                    try database.execute("ALTER TABLE messages ADD COLUMN attachments_json TEXT NOT NULL DEFAULT '[]'", operation: "migration 2 attachment metadata")
                    try database.execute("UPDATE schema_version SET version=2 WHERE singleton=1", operation: "finish migration 2")
                }
            }
            if version < 3 {
                try database.transaction("migration 3") {
                    try database.execute("ALTER TABLE messages ADD COLUMN delivery_status TEXT NOT NULL DEFAULT 'succeeded' CHECK(delivery_status IN ('queued','streaming','succeeded','failed','cancelled'))", operation: "migration 3 delivery status")
                    try database.execute("ALTER TABLE messages ADD COLUMN delivery_error TEXT", operation: "migration 3 delivery error")
                    try database.execute("ALTER TABLE messages ADD COLUMN reasoning_text TEXT NOT NULL DEFAULT ''", operation: "migration 3 reasoning")
                    try database.execute("ALTER TABLE messages ADD COLUMN tool_activities_json TEXT NOT NULL DEFAULT '[]'", operation: "migration 3 tool activity")
                    try database.execute("ALTER TABLE messages ADD COLUMN reply_to_message_id TEXT", operation: "migration 3 reply reference")
                    try database.execute("ALTER TABLE messages ADD COLUMN reactions_json TEXT NOT NULL DEFAULT '[]'", operation: "migration 3 reactions")
                    try database.execute("UPDATE schema_version SET version=3 WHERE singleton=1", operation: "finish migration 3")
                }
            }
            if version < 4 {
                try database.transaction("migration 4") {
                    try database.execute("ALTER TABLE conversations ADD COLUMN hidden_at REAL NOT NULL DEFAULT 0", operation: "migration 4 hidden chats")
                    try database.execute("CREATE INDEX idx_conversations_hidden_at ON conversations(hidden_at, updated_at DESC)", operation: "migration 4 hidden chat index")
                    try database.execute("UPDATE schema_version SET version=4 WHERE singleton=1", operation: "finish migration 4")
                }
            }
            if version < 5 {
                try database.transaction("migration 5") {
                    try database.execute("CREATE INDEX idx_conversations_page ON conversations(updated_at DESC, id DESC)", operation: "migration 5 conversation page index")
                    try database.execute("UPDATE schema_version SET version=5 WHERE singleton=1", operation: "finish migration 5")
                }
            }
            if version < 6 {
                try database.transaction("migration 6") {
                    try database.execute("ALTER TABLE conversations ADD COLUMN next_message_ordinal INTEGER NOT NULL DEFAULT 0", operation: "migration 6 message ordinal high-water mark")
                    try database.execute("UPDATE conversations SET next_message_ordinal = COALESCE((SELECT MAX(ordinal) + 1 FROM messages WHERE messages.conversation_id = conversations.id), 0)", operation: "migration 6 initialize message ordinals")
                    try database.execute("CREATE INDEX idx_messages_page ON messages(conversation_id, ordinal DESC, id DESC)", operation: "migration 6 message page index")
                    try database.execute("UPDATE schema_version SET version=6 WHERE singleton=1", operation: "finish migration 6")
                }
            }
            if version < 7 {
                try database.transaction("migration 7") {
                    try database.execute("ALTER TABLE messages ADD COLUMN transcript_cards_json TEXT NOT NULL DEFAULT '[]'", operation: "migration 7 transcript cards")
                    try database.execute("UPDATE schema_version SET version=7 WHERE singleton=1", operation: "finish migration 7")
                }
            }
            if version < 8 {
                try database.transaction("migration 8") {
                    try database.execute("ALTER TABLE conversations ADD COLUMN reasoning_effort TEXT NOT NULL DEFAULT 'disabled' CHECK(reasoning_effort IN ('disabled','minimal','low','medium','high','xhigh'))", operation: "migration 8 conversation reasoning effort")
                    try database.execute("UPDATE schema_version SET version=8 WHERE singleton=1", operation: "finish migration 8")
                }
            }
            if version < 9 {
                try database.transaction("migration 9") {
                    try database.execute("CREATE VIRTUAL TABLE message_search USING fts5(conversation_id UNINDEXED,message_id UNINDEXED,role UNINDEXED,timestamp UNINDEXED,body,tokenize='unicode61')", operation: "migration 9 message search")
                    try database.execute("CREATE TABLE media_search(conversation_id TEXT NOT NULL,message_id TEXT NOT NULL,attachment_id TEXT NOT NULL,name TEXT NOT NULL,mime_type TEXT NOT NULL,kind TEXT NOT NULL,timestamp REAL NOT NULL,width INTEGER NOT NULL DEFAULT 0,height INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(conversation_id,message_id,attachment_id)) STRICT", operation: "migration 9 media search")
                    try database.execute("CREATE VIRTUAL TABLE media_search_fts USING fts5(conversation_id UNINDEXED,message_id UNINDEXED,attachment_id UNINDEXED,content,tokenize='unicode61')", operation: "migration 9 media full-text search")
                    try database.execute("CREATE INDEX idx_media_search_recency ON media_search(timestamp DESC,message_id DESC)", operation: "migration 9 media recency")
                    try database.execute("CREATE TABLE global_search_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),ready INTEGER NOT NULL CHECK(ready IN (0,1)),generation INTEGER NOT NULL) STRICT", operation: "migration 9 global search state")
                    try database.execute("INSERT INTO global_search_state(singleton,ready,generation) VALUES(1,0,0)", operation: "migration 9 seed global search state")
                    try database.execute("UPDATE schema_version SET version=9 WHERE singleton=1", operation: "finish migration 9")
                }
            }
            if version < 10 {
                try database.transaction("migration 10") {
                    try database.execute("ALTER TABLE messages ADD COLUMN short_address TEXT NOT NULL DEFAULT ''", operation: "migration 10 message addresses")
                    try database.execute("UPDATE schema_version SET version=10 WHERE singleton=1", operation: "finish migration 10")
                }
            }
            if version < 11 {
                try database.transaction("migration 11") {
                    try database.execute("ALTER TABLE conversations ADD COLUMN message_addresses_json TEXT NOT NULL DEFAULT '{}'", operation: "migration 11 reserved message addresses")
                    try database.execute("UPDATE schema_version SET version=11 WHERE singleton=1", operation: "finish migration 11")
                }
            }
            if version < 12 {
                try database.transaction("migration 12") {
                    try database.execute("ALTER TABLE conversations ADD COLUMN agent_binding_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 12 direct agent binding")
                    try database.execute("UPDATE schema_version SET version=12 WHERE singleton=1", operation: "finish migration 12")
                }
            }
            if version < 13 {
                try database.transaction("migration 13") {
                    try database.execute("ALTER TABLE messages ADD COLUMN agent_message_source_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 13 peer attribution")
                    try database.execute("UPDATE schema_version SET version=13 WHERE singleton=1", operation: "finish migration 13")
                }
            }
            if version < 14 {
                try database.transaction("migration 14") {
                    try database.execute("ALTER TABLE messages ADD COLUMN remote_attachment_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 14 remote attachment")
                    try database.execute("UPDATE schema_version SET version=14 WHERE singleton=1", operation: "finish migration 14")
                }
            }
            if version < 15 {
                try database.transaction("migration 15") {
                    try database.execute("ALTER TABLE messages ADD COLUMN remote_images_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 15 remote images")
                    try database.execute("UPDATE schema_version SET version=15 WHERE singleton=1", operation: "finish migration 15")
                }
            }
            if version < 16 {
                try database.transaction("migration 16") {
                    try database.execute("ALTER TABLE messages ADD COLUMN image_gallery_layout_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 16 image gallery layout")
                    try database.execute("UPDATE schema_version SET version=16 WHERE singleton=1", operation: "finish migration 16")
                }
            }
            if version < 17 {
                try database.transaction("migration 17") {
                    try database.execute("CREATE TABLE IF NOT EXISTS conversation_read_state(conversation_id TEXT PRIMARY KEY NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,last_activity_at REAL NOT NULL DEFAULT 0,last_viewed_at REAL NOT NULL DEFAULT 0,manual_unread INTEGER NOT NULL DEFAULT 0 CHECK(manual_unread IN (0,1)),unread_count INTEGER NOT NULL DEFAULT 0 CHECK(unread_count>=0)) STRICT", operation: "migration 17 conversation unread")
                    try database.execute("CREATE TABLE IF NOT EXISTS conversation_activity_receipts(conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,message_id TEXT NOT NULL,activity_at REAL NOT NULL,PRIMARY KEY(conversation_id,message_id)) STRICT", operation: "migration 17 unread receipts")
                    try Self.seedUnreadHistory(database)
                    try database.execute("UPDATE schema_version SET version=17 WHERE singleton=1", operation: "finish migration 17")
                }
            }
            if version < 18 {
                try database.transaction("migration 18") {
                    try database.execute("ALTER TABLE messages ADD COLUMN external_channel_source_json TEXT NOT NULL DEFAULT 'null'", operation: "migration 18 remote human provenance")
                    try database.execute("UPDATE schema_version SET version=18 WHERE singleton=1", operation: "finish migration 18")
                }
            }
            if version < 19 {
                // SQLite cannot alter an existing CHECK constraint. Rebuild
                // only the parent table with foreign-key actions disabled for
                // this connection, then verify every reference before commit.
                try database.execute("PRAGMA foreign_keys = OFF", operation: "prepare migration 19")
                do {
                    try database.transaction("migration 19") {
                        let current = try schemaVersionSync(database)
                        if current >= 19 { return } // Another process finished while waiting for the write lock.
                        guard current == 18 else { throw PersistenceError.migration(version: current, message: "unexpected schema during migration 19") }
                        try database.execute("CREATE TABLE conversations_v19(id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, provider_id TEXT NOT NULL, model_id TEXT NOT NULL, updated_at REAL NOT NULL, hidden_at REAL NOT NULL DEFAULT 0, next_message_ordinal INTEGER NOT NULL DEFAULT 0, reasoning_effort TEXT NOT NULL DEFAULT 'disabled' CHECK(reasoning_effort IN ('disabled','minimal','low','medium','high','xhigh','max')), message_addresses_json TEXT NOT NULL DEFAULT '{}', agent_binding_json TEXT NOT NULL DEFAULT 'null') STRICT", operation: "migration 19 conversations")
                        try database.execute("INSERT INTO conversations_v19(id,title,provider_id,model_id,updated_at,hidden_at,next_message_ordinal,reasoning_effort,message_addresses_json,agent_binding_json) SELECT id,title,provider_id,model_id,updated_at,hidden_at,next_message_ordinal,reasoning_effort,message_addresses_json,agent_binding_json FROM conversations", operation: "migration 19 copy conversations")
                        try database.execute("DROP TABLE conversations", operation: "migration 19 replace conversations")
                        try database.execute("ALTER TABLE conversations_v19 RENAME TO conversations", operation: "migration 19 rename conversations")
                        try database.execute("CREATE INDEX idx_conversations_updated_at ON conversations(updated_at DESC)", operation: "migration 19 conversation index")
                        try database.execute("CREATE INDEX idx_conversations_hidden_at ON conversations(hidden_at, updated_at DESC)", operation: "migration 19 hidden index")
                        try database.execute("CREATE INDEX idx_conversations_page ON conversations(updated_at DESC, id DESC)", operation: "migration 19 page index")
                        let foreignKeys = try database.prepare("PRAGMA foreign_key_check", operation: "migration 19 verify references")
                        guard try foreignKeys.step() == SQLITE_DONE else { throw PersistenceError.corrupt(operation: "migration 19 foreign key check") }
                        try database.execute("UPDATE schema_version SET version=19 WHERE singleton=1", operation: "finish migration 19")
                    }
                } catch {
                    try? database.execute("PRAGMA foreign_keys = ON", operation: "restore foreign keys after migration 19 failure")
                    throw error
                }
                try database.execute("PRAGMA foreign_keys = ON", operation: "restore foreign keys after migration 19")
            }
            if version < 20 {
                try database.transaction("migration 20") {
                    let current = try schemaVersionSync(database)
                    if current >= 20 && current <= Self.currentSchemaVersion { return }
                    guard current == 19 else { throw PersistenceError.migration(version: current, message: "unexpected schema during migration 20") }
                    try database.execute("CREATE TABLE IF NOT EXISTS deleted_conversations(id TEXT PRIMARY KEY NOT NULL) STRICT", operation: "migration 20 deletion authority")
                    try database.execute("CREATE TABLE IF NOT EXISTS conversation_recreations(id TEXT PRIMARY KEY NOT NULL REFERENCES deleted_conversations(id) ON DELETE CASCADE, token TEXT NOT NULL) STRICT", operation: "migration 20 conversation incarnations")
                    let columns = try database.prepare("PRAGMA table_info(deleted_conversations)", operation: "verify deletion authority")
                    guard try columns.step() == SQLITE_ROW, columns.text(1) == "id", columns.text(2).uppercased() == "TEXT",
                          columns.int(3) == 1, columns.int(5) == 1, try columns.step() == SQLITE_DONE else {
                        throw PersistenceError.migration(version: current, message: "invalid deletion authority schema")
                    }
                    try database.execute("UPDATE schema_version SET version=20 WHERE singleton=1", operation: "finish migration 20")
                }
            }
            if version < 21 {
                try database.transaction("migration 21") {
                    let current = try schemaVersionSync(database)
                    if current == 21 { return }
                    guard current == 20 else { throw PersistenceError.migration(version: current, message: "unexpected schema during migration 21") }
                    try database.execute("CREATE TABLE IF NOT EXISTS conversation_owner_epochs(account_id TEXT NOT NULL, agent_id TEXT NOT NULL, epoch INTEGER NOT NULL CHECK(epoch > 0), PRIMARY KEY(account_id,agent_id)) STRICT", operation: "migration 21 owner epochs")
                    let seed = """
                    INSERT OR IGNORE INTO conversation_owner_epochs(account_id,agent_id,epoch)
                    SELECT json_extract(agent_binding_json,'$.accountID'),upper(json_extract(agent_binding_json,'$.agentID')),1
                    FROM conversations WHERE json_type(agent_binding_json)='object'
                    """
                    try database.execute(seed, operation: "migration 21 seed owner epochs")
                    let bumpNew = """
                    INSERT INTO conversation_owner_epochs(account_id,agent_id,epoch)
                    SELECT json_extract(NEW.agent_binding_json,'$.accountID'),upper(json_extract(NEW.agent_binding_json,'$.agentID')),1
                    WHERE json_type(NEW.agent_binding_json)='object'
                    ON CONFLICT(account_id,agent_id) DO UPDATE SET epoch=epoch+1;
                    """
                    let bumpOld = """
                    INSERT INTO conversation_owner_epochs(account_id,agent_id,epoch)
                    SELECT json_extract(OLD.agent_binding_json,'$.accountID'),upper(json_extract(OLD.agent_binding_json,'$.agentID')),1
                    WHERE json_type(OLD.agent_binding_json)='object'
                    ON CONFLICT(account_id,agent_id) DO UPDATE SET epoch=epoch+1;
                    """
                    try database.execute("CREATE TRIGGER IF NOT EXISTS conversation_owner_epoch_insert AFTER INSERT ON conversations BEGIN \(bumpNew) END", operation: "migration 21 owner insert fence")
                    try database.execute("CREATE TRIGGER IF NOT EXISTS conversation_owner_epoch_delete AFTER DELETE ON conversations BEGIN \(bumpOld) END", operation: "migration 21 owner delete fence")
                    try database.execute("CREATE TRIGGER IF NOT EXISTS conversation_owner_epoch_update AFTER UPDATE OF agent_binding_json,hidden_at ON conversations WHEN json_extract(OLD.agent_binding_json,'$.accountID') IS NOT json_extract(NEW.agent_binding_json,'$.accountID') OR upper(json_extract(OLD.agent_binding_json,'$.agentID')) IS NOT upper(json_extract(NEW.agent_binding_json,'$.agentID')) OR OLD.hidden_at != NEW.hidden_at BEGIN \(bumpOld) \(bumpNew) END", operation: "migration 21 owner update fence")
                    try database.execute("UPDATE schema_version SET version=21 WHERE singleton=1", operation: "finish migration 21")
                }
            }
        } catch let error as PersistenceError { throw error }
        catch { throw PersistenceError.migration(version: 1, message: error.localizedDescription) }
    }

    static func reconcileGlobalSearchIndexes(_ database: SQLiteDatabase) throws {
        let canonicalMessages = try count(database, sql: "SELECT COUNT(*) FROM messages", operation: "count canonical messages")
        let indexedMessages = (try? count(database, sql: "SELECT COUNT(*) FROM message_search", operation: "count indexed messages")) ?? -1
        let canonicalMedia = try countAttachmentRows(database)
        let indexedMedia = (try? count(database, sql: "SELECT COUNT(*) FROM media_search", operation: "count indexed media")) ?? -1
        let indexedMediaFTS = (try? count(database, sql: "SELECT COUNT(*) FROM media_search_fts", operation: "count full-text indexed media")) ?? -1
        let readiness = (try? count(database, sql: "SELECT ready FROM global_search_state WHERE singleton=1", operation: "read index readiness")) ?? 0
        guard readiness == 1, canonicalMessages == indexedMessages, canonicalMedia == indexedMedia, canonicalMedia == indexedMediaFTS else {
            try ConversationRecovery.rebuildIndexes(database)
            return
        }
    }

    private static func count(_ database: SQLiteDatabase, sql: String, operation: String) throws -> Int {
        let statement = try database.prepare(sql, operation: operation)
        return try statement.step() == SQLITE_ROW ? statement.int(0) : 0
    }

    private static func countAttachmentRows(_ database: SQLiteDatabase) throws -> Int {
        let statement = try database.prepare("SELECT attachments_json FROM messages", operation: "count canonical attachments")
        var count = 0
        while try statement.step() == SQLITE_ROW {
            let attachments: [AttachmentMetadata] = try decodeJSON(statement.text(0), table: "messages", row: "search-reconcile", field: "attachments_json")
            count += Set(attachments.map(\.id)).count
        }
        return count
    }

    private static func schemaVersionSync(_ database: SQLiteDatabase) throws -> Int {
        let statement = try database.prepare("SELECT version FROM schema_version WHERE singleton=1", operation: "read schema version")
        return try statement.step() == SQLITE_ROW ? statement.int(0) : 0
    }

    private static func normalizedLimit(_ requested: Int) -> Int {
        min(max(requested, 1), 500)
    }

    static func decodeConversationMetadata(_ statement: SQLiteStatement) throws -> Conversation {
        guard let id = UUID(uuidString: statement.text(0)) else {
            throw PersistenceError.corrupt(operation: "decode conversation id")
        }
        let updatedAt = statement.double(4), hiddenAt = statement.double(5)
        guard updatedAt.isFinite, hiddenAt.isFinite else { throw PersistenceError.invalidData(table: "conversations", row: id.uuidString, field: "timestamp") }
        guard let reasoningEffort = ReasoningEffort(rawValue: statement.text(6)) else {
            throw PersistenceError.invalidData(table: "conversations", row: id.uuidString, field: "reasoning_effort")
        }
        var conversation = Conversation(
            id: id,
            title: statement.text(1),
            providerID: ProviderID(rawValue: statement.text(2)),
            modelID: ModelID(rawValue: statement.text(3)),
            reasoningEffort: reasoningEffort,
            messages: [],
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            hiddenAt: hiddenAt > 0 ? Date(timeIntervalSince1970: hiddenAt) : nil
        )
        conversation.messageAddressReservations = try decodeJSON(statement.text(7), table: "conversations", row: id.uuidString, field: "message_addresses_json")
        conversation.agentBinding = try decodeJSON(statement.text(8), table: "conversations", row: id.uuidString, field: "agent_binding_json")
        return conversation
    }

    static func decodeMessage(_ statement: SQLiteStatement) throws -> ChatMessage {
        let rawID = statement.text(0)
        guard let id = UUID(uuidString: rawID) else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "id") }
        guard let role = MessageRole(rawValue: statement.text(1)) else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "role") }
        let attachments: [AttachmentMetadata] = try decodeJSON(statement.text(4), table: "messages", row: rawID, field: "attachments_json")
        guard let delivery = MessageDeliveryStatus(rawValue: statement.text(5)) else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "delivery_status") }
        let activities: [ToolActivity] = try decodeJSON(statement.text(8), table: "messages", row: rawID, field: "tool_activities_json")
        let rawReplyID = statement.text(9)
        let replyID: UUID?
        if rawReplyID.isEmpty { replyID = nil }
        else if let value = UUID(uuidString: rawReplyID) { replyID = value }
        else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "reply_to_message_id") }
        let reactions: [ChatReaction] = try decodeJSON(statement.text(10), table: "messages", row: rawID, field: "reactions_json")
        let transcriptCards: [TranscriptCard] = try decodeJSON(statement.text(11), table: "messages", row: rawID, field: "transcript_cards_json")
        let source: AgentMessageSource? = try decodeJSON(statement.text(13), table: "messages", row: rawID, field: "agent_message_source_json")
        let remote: RemoteAttachmentReference? = try decodeJSON(statement.text(14), table: "messages", row: rawID, field: "remote_attachment_json")
        let remoteImages: RemoteImageGallery? = try decodeJSON(statement.text(15), table: "messages", row: rawID, field: "remote_images_json")
        let imageGalleryLayout: ImageGalleryLayout? = try decodeJSON(statement.text(16), table: "messages", row: rawID, field: "image_gallery_layout_json")
        let external: ExternalChannelMessageSource? = try decodeJSON(statement.text(17), table: "messages", row: rawID, field: "external_channel_source_json")
        guard source == nil || role == .assistant else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "agent_message_source_json") }
        guard imageGalleryLayout == nil || imageGalleryLayout?.matches(attachments: attachments, remoteGallery: remoteImages) == true else {
            throw PersistenceError.invalidData(table: "messages", row: rawID, field: "image_gallery_layout_json")
        }
        let createdAt = statement.double(3)
        guard createdAt.isFinite else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "created_at") }
        let message = ChatMessage(
            id: id,
            role: role,
            text: statement.text(2),
            createdAt: Date(timeIntervalSince1970: createdAt),
            attachments: attachments,
            deliveryStatus: delivery,
            deliveryError: statement.text(6).isEmpty ? nil : statement.text(6),
            reasoningText: statement.text(7),
            toolActivities: activities,
            transcriptCards: transcriptCards,
            replyToMessageID: replyID,
            reactions: reactions,
            shortAddress: statement.text(12).isEmpty ? nil : statement.text(12),
            agentMessageSource: source,
            externalChannelSource: external,
            remoteAttachment: remote,
            remoteImages: remoteImages,
            imageGalleryLayout: imageGalleryLayout
        )
        guard message.hasValidExternalChannelSource else {
            throw PersistenceError.invalidData(table: "messages", row: rawID, field: "external_channel_source_json")
        }
        return message
    }

    private static func decodeJSON<T: Decodable>(_ value: String, table: String, row: String, field: String) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: Data(value.utf8)) }
        catch { throw PersistenceError.invalidData(table: table, row: row, field: field) }
    }
}
