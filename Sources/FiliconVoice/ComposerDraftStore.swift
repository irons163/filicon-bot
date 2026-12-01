import Darwin
import Foundation
import CryptoKit
import FiliconDomain

public struct ComposerDraft: Codable, Equatable, Sendable {
    public var text: String
    public var replyToMessageID: UUID?

    public init(text: String = "", replyToMessageID: UUID? = nil) {
        self.text = text
        self.replyToMessageID = replyToMessageID
    }
}

/// A send remains recoverable until the caller has checked the durable
/// transcript after its owning process is known to have stopped.
public struct PendingComposerSend: Codable, Equatable, Sendable {
    public let conversationID: UUID
    public let messageID: UUID
    public let accountID: String
    public let draft: ComposerDraft
    public let processID: Int32
    public let processStartSeconds: Int64?
    public let processStartMicroseconds: Int64?

    public init(conversationID: UUID, messageID: UUID, accountID: String, draft: ComposerDraft,
                processID: Int32, processStartSeconds: Int64?, processStartMicroseconds: Int64?) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.accountID = accountID
        self.draft = draft
        self.processID = processID
        self.processStartSeconds = processStartSeconds
        self.processStartMicroseconds = processStartMicroseconds
    }
}

public enum ComposerSendResolution: Equatable, Sendable {
    case committed, restored, conflict, changed
}

public enum ComposerSendJournalError: Error, Equatable {
    case invalidRecord, draftChanged, duplicateMessage, legacyConflict, duplicateDraft, preservedDraftLimit
}

public struct StagedLegacyComposerDraft: Codable, Equatable, Sendable {
    public let id: UUID
    public let draft: ComposerDraft

    public init(id: UUID, draft: ComposerDraft) {
        self.id = id
        self.draft = draft
    }
}

public struct PreservedComposerDraft: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let draft: ComposerDraft

    public init(id: UUID, draft: ComposerDraft) {
        self.id = id
        self.draft = draft
    }
}

public struct ComposerLegacyDraftStatus: Equatable, Sendable {
    public let hasUnassignedDraft: Bool
    public let stagedDraft: StagedLegacyComposerDraft?
    public let preservedDrafts: [PreservedComposerDraft]
}

public struct ComposerSendRecoveryReport: Equatable, Sendable {
    public var committed: [PendingComposerSend] = []
    public var restored: [PendingComposerSend] = []
    public var conflicts: [PendingComposerSend] = []
    public var waiting: [PendingComposerSend] = []
    public var unavailable: [PendingComposerSend] = []

    public init() {}
}

private func composerLegacyFingerprint(_ draft: ComposerDraft) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return SHA256.hash(data: try encoder.encode(draft)).map { String(format: "%02x", $0) }.joined()
}

private func legacyBackupID(_ draft: ComposerDraft) throws -> UUID {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let bytes = Array(SHA256.hash(data: try encoder.encode(draft)).prefix(16))
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
}

private struct StoredComposerDraft: Codable {
    var text: String
    var replyToMessageID: UUID?
    var pendingSends: [PendingComposerSend]?
    var legacyBackup: StagedLegacyComposerDraft?
    var legacyClaim: String?
    var preservedDrafts: [PreservedComposerDraft]?
    // IDs only: dismissal must not retain the removed draft's contents.
    var dismissedDraftIDs: [UUID]?

    var snapshot: ComposerDraft { ComposerDraft(text: text, replyToMessageID: replyToMessageID) }
    init(_ draft: ComposerDraft, pendingSends: [PendingComposerSend]? = nil, legacyBackup: StagedLegacyComposerDraft? = nil,
         legacyClaim: String? = nil, preservedDrafts: [PreservedComposerDraft]? = nil, dismissedDraftIDs: [UUID]? = nil) {
        text = draft.text
        replyToMessageID = draft.replyToMessageID
        self.pendingSends = pendingSends
        self.legacyBackup = legacyBackup
        self.legacyClaim = legacyClaim
        self.preservedDrafts = preservedDrafts
        self.dismissedDraftIDs = dismissedDraftIDs
    }

    private enum CodingKeys: String, CodingKey { case text, replyToMessageID, pendingSends, legacyBackup, legacyClaim, preservedDrafts, dismissedDraftIDs }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        replyToMessageID = try container.decodeIfPresent(UUID.self, forKey: .replyToMessageID)
        pendingSends = try container.decodeIfPresent([PendingComposerSend].self, forKey: .pendingSends)
        preservedDrafts = try container.decodeIfPresent([PreservedComposerDraft].self, forKey: .preservedDrafts)
        dismissedDraftIDs = try container.decodeIfPresent([UUID].self, forKey: .dismissedDraftIDs)
        if !container.contains(.legacyBackup) {
            legacyBackup = nil
        } else if try container.decodeNil(forKey: .legacyBackup) {
            legacyBackup = nil
        } else if let staged = try? container.decode(StagedLegacyComposerDraft.self, forKey: .legacyBackup) {
            legacyBackup = staged
        } else {
            let old = try container.decode(ComposerDraft.self, forKey: .legacyBackup)
            legacyBackup = StagedLegacyComposerDraft(id: try legacyBackupID(old), draft: old)
        }
        if !container.contains(.legacyClaim) {
            legacyClaim = nil
        } else if try container.decodeNil(forKey: .legacyClaim) {
            legacyClaim = nil
        } else if let fingerprint = try? container.decode(String.self, forKey: .legacyClaim) {
            legacyClaim = fingerprint
        } else {
            legacyClaim = try composerLegacyFingerprint(container.decode(ComposerDraft.self, forKey: .legacyClaim))
        }
    }
}

public actor ComposerDraftStore {
    private let url: URL
    private let fileManager: FileManager

    public init(url: URL, fileManager: FileManager = .default) {
        self.url = url
        self.fileManager = fileManager
    }

    public static func defaultURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Filicon", directoryHint: .isDirectory)
            .appending(path: "composer-drafts.json")
    }

    public static func scopedURL(for legacyURL: URL) -> URL {
        let base = legacyURL.deletingPathExtension().lastPathComponent
        let name = legacyURL.pathExtension.isEmpty ? "\(base)-v2" : "\(base)-v2.\(legacyURL.pathExtension)"
        return legacyURL.deletingLastPathComponent().appending(path: name)
    }

    private var scopedURL: URL { Self.scopedURL(for: url) }

    public func draft(for conversationID: UUID) throws -> String {
        try snapshot(for: conversationID).text
    }

    public func snapshot(for conversationID: UUID) throws -> ComposerDraft {
        try withLock { directory in
            try load(directory: directory, from: url)[conversationID.uuidString]?.snapshot ?? ComposerDraft()
        }
    }

    public func save(_ draft: String, for conversationID: UUID) throws {
        try withLock { directory in
            var values = try load(directory: directory, from: url)
            var snapshot = values[conversationID.uuidString]?.snapshot ?? ComposerDraft()
            snapshot.text = draft
            put(snapshot, forKey: conversationID.uuidString, in: &values)
            try persist(values, to: url)
        }
    }

    public func save(_ draft: ComposerDraft, for conversationID: UUID) throws {
        try withLock { directory in
            var values = try load(directory: directory, from: url)
            put(draft, forKey: conversationID.uuidString, in: &values)
            try persist(values, to: url)
        }
    }

    public func remove(for conversationID: UUID) throws {
        try save(ComposerDraft(), for: conversationID)
    }

    public func snapshot(for conversationID: UUID, accountID: String) throws -> ComposerDraft {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in try load(directory: directory, from: scopedURL)[key]?.snapshot ?? ComposerDraft() }
    }

    public func draft(for conversationID: UUID, accountID: String) throws -> String {
        try snapshot(for: conversationID, accountID: accountID).text
    }

    public func save(_ draft: ComposerDraft, for conversationID: UUID, accountID: String) throws {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            put(draft, forKey: key, in: &values)
            try persist(values, to: scopedURL)
        }
    }

    /// Add a separately recoverable draft without replacing the active editor,
    /// pending sends, legacy data, or other saved drafts. The supplied fence
    /// must cover the account, destination ownership, and initiating action;
    /// it is held synchronously across the cross-process read and write.
    /// Repeating the same ID and content is an idempotent no-op. Once dismissed,
    /// the ID remains consumed without retaining or comparing the draft text.
    @discardableResult
    public func stagePreservedDraft(_ draft: ComposerDraft, id: UUID, for conversationID: UUID,
                                    accountID: String, fence: any SynchronousExecutionFence) throws -> Bool {
        guard draft != ComposerDraft(), !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              draft.text.utf8.count <= 16_384 else { throw ComposerSendJournalError.invalidRecord }
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try fence.commit {
            try withLock { directory in
                var values = try load(directory: directory, from: scopedURL)
                for (existingKey, existing) in values {
                    if (existing.dismissedDraftIDs ?? []).contains(id) {
                        guard existingKey == key else { throw ComposerSendJournalError.duplicateDraft }
                        return false
                    }
                    guard let match = existing.preservedDrafts?.first(where: { $0.id == id }) else { continue }
                    guard existingKey == key, match.draft == draft else { throw ComposerSendJournalError.duplicateDraft }
                    return false
                }
                var record = values[key] ?? StoredComposerDraft(ComposerDraft())
                guard (record.preservedDrafts?.count ?? 0) < 128 else { throw ComposerSendJournalError.preservedDraftLimit }
                record.preservedDrafts = (record.preservedDrafts ?? []) + [PreservedComposerDraft(id: id, draft: draft)]
                values[key] = record
                try persist(values, to: scopedURL)
                return true
            }
        }
    }

    /// Protect both the durable value and any unsaved cached value before the
    /// first edit of a composer whose prior draft has not yet been presented.
    public func savePreservingExisting(_ draft: ComposerDraft, cachedDrafts: [ComposerDraft],
                                       for conversationID: UUID, accountID: String) throws {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            var record = values[key] ?? StoredComposerDraft(ComposerDraft())
            preserve([record.snapshot] + cachedDrafts, except: draft, in: &record)
            record.text = draft.text
            record.replyToMessageID = draft.replyToMessageID
            if isEmpty(record) { values.removeValue(forKey: key) } else { values[key] = record }
            try persist(values, to: scopedURL)
        }
    }

    /// Compare with the caller's last observed value while holding the same
    /// cross-process lock as the write. A stale writer preserves any newer
    /// durable value before replacing it; a navigation-only save is a no-op.
    @discardableResult
    public func saveComparing(_ draft: ComposerDraft, expected: ComposerDraft?, cachedDrafts: [ComposerDraft],
                              for conversationID: UUID, accountID: String) throws -> Bool {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            var record = values[key] ?? StoredComposerDraft(ComposerDraft())
            if let expected, expected == draft, cachedDrafts.isEmpty { return false }
            let previousCount = record.preservedDrafts?.count ?? 0
            let competing = expected == nil || record.snapshot != expected ? [record.snapshot] : []
            preserve(competing + cachedDrafts, except: draft, in: &record)
            record.text = draft.text
            record.replyToMessageID = draft.replyToMessageID
            if isEmpty(record) { values.removeValue(forKey: key) } else { values[key] = record }
            try persist(values, to: scopedURL)
            return (record.preservedDrafts?.count ?? 0) > previousCount
        }
    }

    public func save(_ text: String, for conversationID: UUID, accountID: String) throws {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            var draft = values[key]?.snapshot ?? ComposerDraft()
            draft.text = text
            put(draft, forKey: key, in: &values)
            try persist(values, to: scopedURL)
        }
    }

    public func remove(for conversationID: UUID, accountID: String) throws {
        try save(ComposerDraft(), for: conversationID, accountID: accountID)
    }

    /// Legacy entries did not record their account. An explicit user choice
    /// stages one separately from the current draft, so edits during recovery
    /// cannot overwrite it and a second account cannot claim the same version.
    /// The old file is left intact: older app versions may still be writing it.
    public func stageLegacyDraft(for conversationID: UUID, accountID: String) throws -> Bool {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            let legacyValues = try load(directory: directory, from: url)
            var values = try load(directory: directory, from: scopedURL)
            let legacyKey = conversationID.uuidString
            let claimKey = "legacy-claim:\(legacyKey)"
            guard let legacy = legacyValues[legacyKey], legacy.snapshot != ComposerDraft() else { return false }
            let fingerprint = try composerLegacyFingerprint(legacy.snapshot)
            guard values[claimKey]?.legacyClaim != fingerprint else { return false }
            var target = values[key] ?? StoredComposerDraft(ComposerDraft())
            guard legacy.pendingSends?.isEmpty ?? true, legacy.legacyBackup == nil,
                  target.legacyBackup == nil else {
                throw ComposerSendJournalError.legacyConflict
            }
            target.legacyBackup = StagedLegacyComposerDraft(id: UUID(), draft: legacy.snapshot)
            values[key] = target
            values[claimKey] = StoredComposerDraft(ComposerDraft(), legacyClaim: fingerprint)
            try persist(values, to: scopedURL)
            return true
        }
    }

    public func stagedLegacyDraft(for conversationID: UUID, accountID: String) throws -> StagedLegacyComposerDraft? {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in try load(directory: directory, from: scopedURL)[key]?.legacyBackup }
    }

    public func preservedDrafts(for conversationID: UUID, accountID: String) throws -> [PreservedComposerDraft] {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in try load(directory: directory, from: scopedURL)[key]?.preservedDrafts ?? [] }
    }

    public func legacyDraftStatus(for conversationID: UUID, accountID: String) throws -> ComposerLegacyDraftStatus {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            let legacy = try load(directory: directory, from: url)[conversationID.uuidString]?.snapshot ?? ComposerDraft()
            let values = try load(directory: directory, from: scopedURL)
            let claimed = values["legacy-claim:\(conversationID.uuidString)"]?.legacyClaim
            let fingerprint = legacy == ComposerDraft() ? nil : try composerLegacyFingerprint(legacy)
            return ComposerLegacyDraftStatus(hasUnassignedDraft: fingerprint != nil && fingerprint != claimed,
                stagedDraft: values[key]?.legacyBackup, preservedDrafts: values[key]?.preservedDrafts ?? [])
        }
    }

    public func restorePreservedDraft(_ expected: PreservedComposerDraft, preserving cachedDrafts: [ComposerDraft] = [],
                                      for conversationID: UUID, accountID: String) throws -> ComposerDraft? {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            guard var record = values[key], (record.preservedDrafts ?? []).contains(expected) else { return nil }
            preserve([record.snapshot] + cachedDrafts, except: expected.draft, in: &record)
            record.text = expected.draft.text
            record.replyToMessageID = expected.draft.replyToMessageID
            values[key] = record
            try persist(values, to: scopedURL)
            return expected.draft
        }
    }

    public func discardPreservedDraft(_ expected: PreservedComposerDraft, for conversationID: UUID, accountID: String) throws -> Bool {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            guard var record = values[key], let index = record.preservedDrafts?.firstIndex(of: expected) else { return false }
            record.preservedDrafts?.remove(at: index)
            if record.preservedDrafts?.isEmpty == true { record.preservedDrafts = nil }
            record.dismissedDraftIDs = (record.dismissedDraftIDs ?? []) + [expected.id]
            if isEmpty(record) { values.removeValue(forKey: key) } else { values[key] = record }
            try persist(values, to: scopedURL)
            return true
        }
    }

    /// Keep the staged copy until explicit dismissal and preserve any current
    /// or unsaved cached draft before showing the older version.
    public func restoreStagedLegacyDraft(for conversationID: UUID, accountID: String,
                                         preserving cachedDrafts: [ComposerDraft] = []) throws -> ComposerDraft? {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            guard var record = values[key], let legacy = record.legacyBackup?.draft else { return nil }
            preserve([record.snapshot] + cachedDrafts, except: legacy, in: &record)
            record.text = legacy.text
            record.replyToMessageID = legacy.replyToMessageID
            values[key] = record
            try persist(values, to: scopedURL)
            return legacy
        }
    }

    /// Explicit dismissal compares the full staged value so a stale UI cannot
    /// discard a later recovery. Current edits and pending sends are retained.
    public func discardStagedLegacyDraft(_ expected: StagedLegacyComposerDraft, for conversationID: UUID, accountID: String) throws -> Bool {
        let key = try scopedKey(accountID: accountID, conversationID: conversationID)
        return try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            guard var record = values[key], record.legacyBackup == expected else { return false }
            record.legacyBackup = nil
            if isEmpty(record) { values.removeValue(forKey: key) }
            else { values[key] = record }
            try persist(values, to: scopedURL)
            return true
        }
    }

    /// Move the exact visible draft into the journal under the same lock as
    /// ordinary saves. A stale sender may not consume another instance's edit.
    public func beginSend(_ pending: PendingComposerSend) throws {
        try validate(pending)
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            let key = try scopedKey(accountID: pending.accountID, conversationID: pending.conversationID)
            var record = values[key] ?? StoredComposerDraft(ComposerDraft())
            guard record.snapshot == pending.draft else { throw ComposerSendJournalError.draftChanged }
            guard !values.values.contains(where: { ($0.pendingSends ?? []).contains(where: { $0.messageID == pending.messageID }) }) else {
                throw ComposerSendJournalError.duplicateMessage
            }
            record.pendingSends = (record.pendingSends ?? []) + [pending]
            record.text = ""
            record.replyToMessageID = nil
            values[key] = record
            try persist(values, to: scopedURL)
        }
    }

    public func pendingSends(accountID: String) throws -> [PendingComposerSend] {
        try withLock { directory in
            try load(directory: directory, from: scopedURL).values.flatMap { $0.pendingSends ?? [] }
                .filter { $0.accountID == accountID }
        }
    }

    /// The caller must first check owner liveness and load the canonical
    /// conversation. An unknown transcript state must never be passed as absent.
    public func resolveSend(_ pending: PendingComposerSend, messageIsDurable: Bool) throws -> ComposerSendResolution {
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            let key = try scopedKey(accountID: pending.accountID, conversationID: pending.conversationID)
            guard var record = values[key], let index = record.pendingSends?.firstIndex(of: pending) else {
                return .changed
            }
            if !messageIsDurable && record.snapshot != ComposerDraft() { return .conflict }
            record.pendingSends?.remove(at: index)
            if record.pendingSends?.isEmpty == true { record.pendingSends = nil }
            if !messageIsDurable {
                record.text = pending.draft.text
                record.replyToMessageID = pending.draft.replyToMessageID
            }
            if isEmpty(record) { values.removeValue(forKey: key) }
            else { values[key] = record }
            try persist(values, to: scopedURL)
            return messageIsDurable ? .committed : .restored
        }
    }

    /// Resolve a dead sender without losing its input if a later edit races the
    /// recovery. An absent message is always retained as a separate copy, even
    /// when it can also be put back into an empty composer.
    public func resolveSendPreservingDraft(_ pending: PendingComposerSend, messageIsDurable: Bool) throws -> ComposerSendResolution {
        try withLock { directory in
            var values = try load(directory: directory, from: scopedURL)
            let key = try scopedKey(accountID: pending.accountID, conversationID: pending.conversationID)
            guard var record = values[key], let index = record.pendingSends?.firstIndex(of: pending) else { return .changed }
            let wasEmpty = record.snapshot == ComposerDraft()
            if !messageIsDurable {
                var saved = record.preservedDrafts ?? []
                if !saved.contains(where: { $0.draft == pending.draft }) {
                    saved.append(PreservedComposerDraft(id: UUID(), draft: pending.draft))
                }
                record.preservedDrafts = saved
                if wasEmpty {
                    record.text = pending.draft.text
                    record.replyToMessageID = pending.draft.replyToMessageID
                }
            }
            record.pendingSends?.remove(at: index)
            if record.pendingSends?.isEmpty == true { record.pendingSends = nil }
            if isEmpty(record) { values.removeValue(forKey: key) } else { values[key] = record }
            try persist(values, to: scopedURL)
            return messageIsDurable ? .committed : (wasEmpty ? .restored : .conflict)
        }
    }

    /// Check sender liveness before loading a fresh canonical transcript. The
    /// callbacks must treat uncertain liveness as active, return nil for a
    /// missing conversation, and throw when the matching message is corrupt
    /// or storage is unavailable. No lock is held across either callback.
    public func recoverSends(
        accountID: String,
        senderIsActive: @Sendable (PendingComposerSend) async throws -> Bool,
        canonicalMessageExists: @Sendable (PendingComposerSend) async throws -> Bool?
    ) async throws -> ComposerSendRecoveryReport {
        var report = ComposerSendRecoveryReport()
        for pending in try pendingSends(accountID: accountID) {
            try Task.checkCancellation()
            if try await senderIsActive(pending) {
                report.waiting.append(pending)
                continue
            }
            try Task.checkCancellation()
            guard let durable = try await canonicalMessageExists(pending) else {
                report.unavailable.append(pending)
                continue
            }
            try Task.checkCancellation()
            switch try resolveSend(pending, messageIsDurable: durable) {
            case .committed: report.committed.append(pending)
            case .restored: report.restored.append(pending)
            case .conflict: report.conflicts.append(pending)
            case .changed: break // Another cooperating instance resolved it.
            }
        }
        return report
    }

    private func scopedKey(accountID: String, conversationID: UUID) throws -> String {
        guard !accountID.isEmpty else { throw ComposerSendJournalError.invalidRecord }
        return "account:\(Data(accountID.utf8).base64EncodedString()):\(conversationID.uuidString)"
    }

    private func put(_ draft: ComposerDraft, forKey key: String, in values: inout [String: StoredComposerDraft]) {
        let pending = values[key]?.pendingSends
        let legacy = values[key]?.legacyBackup
        let preserved = values[key]?.preservedDrafts
        let dismissed = values[key]?.dismissedDraftIDs
        let record = StoredComposerDraft(draft, pendingSends: pending, legacyBackup: legacy, preservedDrafts: preserved, dismissedDraftIDs: dismissed)
        if isEmpty(record) { values.removeValue(forKey: key) }
        else { values[key] = record }
    }

    private func isEmpty(_ record: StoredComposerDraft) -> Bool {
        record.snapshot == ComposerDraft() && (record.pendingSends?.isEmpty ?? true)
            && record.legacyBackup == nil && record.legacyClaim == nil && (record.preservedDrafts?.isEmpty ?? true)
            && (record.dismissedDraftIDs?.isEmpty ?? true)
    }

    private func preserve(_ candidates: [ComposerDraft], except current: ComposerDraft, in record: inout StoredComposerDraft) {
        var preserved = record.preservedDrafts ?? []
        for candidate in candidates where candidate != ComposerDraft() && candidate != current {
            if !preserved.contains(where: { $0.draft == candidate }) {
                preserved.append(PreservedComposerDraft(id: UUID(), draft: candidate))
            }
        }
        record.preservedDrafts = preserved.isEmpty ? nil : preserved
    }

    private func persist(_ values: [String: StoredComposerDraft], to destination: URL) throws {
        try JSONEncoder().encode(values).write(to: destination, options: .atomic)
    }

    /// Every cooperating instance reads and writes while holding the same
    /// persistent lock, so a stale in-memory snapshot cannot erase another
    /// conversation. Never unlink this lock while an instance may hold it.
    private func withLock<T>(_ operation: (Int32) throws -> T) throws -> T {
        let root = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError(errno, operation: "open draft directory") }
        defer { Darwin.close(directory) }
        // Concurrent first opens of the same O_CREAT | O_NOFOLLOW lock can
        // transiently return ENOENT on macOS while the other open creates it.
        // Never drop O_NOFOLLOW: retry the same safe open with a bound.
        let openDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        var lock: Int32 = -1
        while lock < 0 {
            lock = Darwin.openat(directory, ".composer-drafts.lock",
                O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
            if lock >= 0 { break }
            let code = errno
            guard code == ENOENT || code == EINTR else { throw posixError(code, operation: "open draft lock") }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < openDeadline else { throw posixError(code, operation: "open draft lock") }
            usleep(1_000)
        }
        guard lock >= 0 else { throw posixError(errno, operation: "open draft lock") }
        defer { Darwin.close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              fchmod(lock, S_IRUSR | S_IWUSR) == 0 else { throw posixError(EINVAL) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else { throw posixError(code) }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw posixError(ETIMEDOUT) }
            usleep(10_000)
        }
        defer { flock(lock, LOCK_UN) }
        return try operation(directory)
    }

    private func load(directory: Int32, from source: URL) throws -> [String: StoredComposerDraft] {
        let descriptor = Darwin.openat(directory, source.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return [:] }
            throw posixError(code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw posixError(EINVAL)
        }
        let data = try handle.readToEnd() ?? Data()
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([String: String].self, from: data) {
            return legacy.mapValues { StoredComposerDraft(ComposerDraft(text: $0)) }
        }
        let values = try decoder.decode([String: StoredComposerDraft].self, from: data)
        var seen: Set<UUID> = []
        var preservedIDs: Set<UUID> = []
        var dismissedIDs: Set<UUID> = []
        for (key, record) in values {
            if key.hasPrefix("legacy-claim:") {
                let suffix = String(key.dropFirst("legacy-claim:".count))
                guard let id = UUID(uuidString: suffix), suffix == id.uuidString,
                      let claimed = record.legacyClaim, claimed.count == 64,
                      claimed.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      record.snapshot == ComposerDraft(), record.legacyBackup == nil,
                      record.pendingSends?.isEmpty ?? true, record.preservedDrafts?.isEmpty ?? true,
                      record.dismissedDraftIDs?.isEmpty ?? true else { throw ComposerSendJournalError.invalidRecord }
            } else if record.legacyClaim != nil {
                throw ComposerSendJournalError.invalidRecord
            }
            if !(record.preservedDrafts?.isEmpty ?? true) || !(record.dismissedDraftIDs?.isEmpty ?? true) {
                let parts = key.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 3, parts[0] == "account", let data = Data(base64Encoded: String(parts[1])),
                      let account = String(data: data, encoding: .utf8),
                      let id = UUID(uuidString: String(parts[2])),
                      key == (try scopedKey(accountID: account, conversationID: id)) else {
                    throw ComposerSendJournalError.invalidRecord
                }
                for entry in record.preservedDrafts ?? [] {
                    guard entry.draft != ComposerDraft(), preservedIDs.insert(entry.id).inserted else {
                        throw ComposerSendJournalError.invalidRecord
                    }
                }
                for id in record.dismissedDraftIDs ?? [] {
                    guard dismissedIDs.insert(id).inserted else { throw ComposerSendJournalError.invalidRecord }
                }
            }
            for pending in record.pendingSends ?? [] {
                try validate(pending)
                guard key == (try scopedKey(accountID: pending.accountID, conversationID: pending.conversationID)),
                      seen.insert(pending.messageID).inserted else {
                    throw ComposerSendJournalError.invalidRecord
                }
            }
        }
        guard preservedIDs.isDisjoint(with: dismissedIDs) else { throw ComposerSendJournalError.invalidRecord }
        return values
    }

    private func validate(_ pending: PendingComposerSend) throws {
        guard pending.draft != ComposerDraft(), !pending.accountID.isEmpty, pending.processID > 0,
              (pending.processStartSeconds == nil) == (pending.processStartMicroseconds == nil) else {
            throw ComposerSendJournalError.invalidRecord
        }
        if let seconds = pending.processStartSeconds, let microseconds = pending.processStartMicroseconds {
            guard seconds > 0, (0..<1_000_000).contains(microseconds) else {
                throw ComposerSendJournalError.invalidRecord
            }
        }
    }

    private func posixError(_ code: Int32, operation: String? = nil) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: operation.map {
            [NSLocalizedDescriptionKey: "\($0): \(String(cString: strerror(code)))"]
        })
    }
}
