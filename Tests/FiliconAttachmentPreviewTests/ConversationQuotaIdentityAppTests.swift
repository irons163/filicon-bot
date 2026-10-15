import Foundation
import Testing
import CustomDump
import CSQLite
import FiliconAppServices
import FiliconDomain
@testable import Filicon

@Suite("Conversation quota canonical identity", .serialized, .timeLimit(.minutes(1)))
@MainActor struct ConversationQuotaIdentityAppTests {
    private struct LedgerSnapshot: Decodable {
        let records: [String: StorageQuotaRecord]
        let reservations: [UUID: StorageQuotaReservation]
    }
    private func snapshot(_ root: URL) throws -> LedgerSnapshot {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(LedgerSnapshot.self, from: Data(contentsOf: root.appending(path: "quota/storage-quota-v1.json")))
    }
    private func waitUntil(_ predicate: () async throws -> Bool) async throws {
        for _ in 0..<800 {
            if try await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test(arguments: ["invalid-json", "ledger-directory"], ["quota", "root"])
    func repairedQuotaRecoversTheExistingModelBeforeWriting(damage: String, entry: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-inplace-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Existing model recovery", messages: [
            .init(role: .user, text: "Original accepted input", createdAt: date),
            .init(role: .assistant, text: "Original completed reply", createdAt: date)
        ], updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Retained in-place peer", messages: [.init(role: .user, text: "Keep peer history", createdAt: date)], updatedAt: date)
        try await store.save([original, peer])
        let seed = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await seed.reconcileQuota()
        let ledgerURL = root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try FileManager.default.removeItem(at: ledgerURL)
        if damage == "invalid-json" { try Data("retain unavailable in-place authority".utf8).write(to: ledgerURL) }
        else { try FileManager.default.createDirectory(at: ledgerURL, withIntermediateDirectories: false) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.conversations = [original, peer]
        await model.reconcileQuota()
        #expect(model.errorMessage != nil)
        try FileManager.default.removeItem(at: ledgerURL); try authority.write(to: ledgerURL)
        if entry == "quota" { await model.reconcileQuota() }
        else {
            await model.reloadRootWorkspace()
            try await waitUntil { model.rootConnection.phase != .loading }
        }
        #expect(model.quotaUsage != nil)
        #expect(model.errorMessage == nil && model.startupBanner == nil)
        let created = await model.createAgent(name: "Recovered in existing model", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(created != nil)
        guard created != nil else { return }
        model.renameConversation(id: original.id, title: "Saved without reopening")
        try await waitUntil {
            let saved = try await store.conversation(id: original.id), quota = try snapshot(root)
            return saved?.title == "Saved without reopening" && quota.reservations.isEmpty
                && quota.records.values.contains { $0.scope == "conversation" && $0.key == original.id.uuidString && $0.generation == 2 }
        }
        let saved = try #require(try await store.conversation(id: original.id)), retained = try await store.conversation(id: peer.id)
        expectNoDifference(saved.messages, original.messages); expectNoDifference(retained, peer)
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: ["rename", "agent"], ["invalid-json", "ledger-directory"])
    func unavailableQuotaCannotCommitNativeWrites(operation: String, damage: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-unavailable-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(title: "Original quota protected history", messages: [
            .init(role: .user, text: "Accepted original input", createdAt: date),
            .init(role: .assistant, text: "Completed original reply", createdAt: date)
        ], updatedAt: date)
        let peer = Conversation(title: "Retained quota peer", messages: [.init(role: .user, text: "Retain peer input", createdAt: date)], updatedAt: date)
        try await store.save([original, peer], activityAt: date)
        let ledgerURL = root.appending(path: "quota/storage-quota-v1.json")
        try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let poison = Data("unavailable quota authority must survive".utf8)
        let evidence: URL
        if damage == "invalid-json" { evidence = ledgerURL }
        else {
            try FileManager.default.createDirectory(at: ledgerURL, withIntermediateDirectories: false)
            evidence = ledgerURL.appending(path: "original-evidence")
        }
        try poison.write(to: evidence)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.conversations = [original, peer]
        if operation == "rename" {
            model.renameConversation(id: original.id, title: "Must not bypass quota")
            try await waitUntil {
                if model.errorMessage != nil { return true }
                return try await store.conversation(id: original.id)?.title == "Must not bypass quota"
            }
        } else {
            let created = await model.createAgent(name: "Must not bypass quota", summary: "", instructions: "", providerID: "fixture", modelID: "test")
            #expect(created == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "agents.json").path))
        }
        let saved = try await store.conversation(id: original.id), savedPeer = try await store.conversation(id: peer.id)
        expectNoDifference(saved, original); expectNoDifference(savedPeer, peer)
        #expect(model.errorMessage != nil)
        #expect(try Data(contentsOf: evidence) == poison)
        await model.reconcileQuota()
        #expect(model.startupBanner != nil && model.startupBanner == model.errorMessage)
        #expect(try Data(contentsOf: evidence) == poison)
    }

    @Test(arguments: ["rename", "agent"])
    func unsafeQuotaRootCannotWriteOrChangeForeignEvidence(operation: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-foreign-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let foreign = root.appending(path: "foreign-authority", directoryHint: .isDirectory)
        let ledger = try StorageQuotaLedger(rootURL: foreign)
        _ = try await ledger.reconcile(authoritativeRecords: [.init(scope: "peer", key: "foreign", byteCount: 17, generation: 9)])
        let ledgerURL = foreign.appending(path: "storage-quota-v1.json"), bytes = try Data(contentsOf: ledgerURL)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(title: "Retained foreign-root target", messages: [.init(role: .user, text: "Keep original input", createdAt: date)], updatedAt: date)
        try await store.save([original])
        try FileManager.default.createSymbolicLink(at: root.appending(path: "quota"), withDestinationURL: foreign)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.conversations = [original]
        if operation == "rename" {
            model.renameConversation(id: original.id, title: "Reject foreign quota")
            try await waitUntil { model.errorMessage != nil }
        } else {
            let created = await model.createAgent(name: "Reject foreign quota", summary: "", instructions: "", providerID: "fixture", modelID: "test")
            #expect(created == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "agents.json").path))
        }
        let saved = try await store.conversation(id: original.id)
        expectNoDifference(saved, original)
        #expect(try Data(contentsOf: ledgerURL) == bytes)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: "quota").path) == foreign.path)
        await model.reconcileQuota()
        #expect(model.startupBanner != nil && model.errorMessage == model.startupBanner)
        #expect(try Data(contentsOf: ledgerURL) == bytes)
    }

    @Test(arguments: ["invalid-json", "ledger-directory"])
    func recoveredQuotaReopensRealWritesAndKeepsTheirLimits(damage: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-repaired-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Before quota repair", messages: [
            .init(role: .user, text: "Original accepted input", createdAt: date),
            .init(role: .assistant, text: "Original completed result", createdAt: date)
        ], updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Retained repair peer", messages: [.init(role: .user, text: "Keep peer input", createdAt: date)], updatedAt: date)
        try await store.save([original, peer])
        let seed = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await seed.reconcileQuota()
        let ledgerURL = root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try FileManager.default.removeItem(at: ledgerURL)
        if damage == "invalid-json" { try Data("invalid repaired authority".utf8).write(to: ledgerURL) }
        else { try FileManager.default.createDirectory(at: ledgerURL, withIntermediateDirectories: false) }
        let unavailable = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await unavailable.reconcileQuota()
        #expect(unavailable.errorMessage != nil)
        try FileManager.default.removeItem(at: ledgerURL); try authority.write(to: ledgerURL)
        let refused = await unavailable.createAgent(name: "Still unavailable", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(refused == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "agents.json").path))
        #expect(try Data(contentsOf: ledgerURL) == authority)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        reopened.conversations = [original, peer]
        await reopened.reconcileQuota()
        reopened.renameConversation(id: original.id, title: "Saved after quota repair")
        try await waitUntil {
            let saved = try await store.conversation(id: original.id), quota = try snapshot(root)
            return saved?.title == "Saved after quota repair" && quota.reservations.isEmpty
                && quota.records.values.contains { $0.scope == "conversation" && $0.key == original.id.uuidString && $0.generation == 2 }
        }
        let saved = try #require(try await store.conversation(id: original.id)), retained = try await store.conversation(id: peer.id)
        expectNoDifference(saved.messages, original.messages); expectNoDifference(retained, peer)
        let first = try snapshot(root), charge = try #require(first.records.values.first { $0.scope == "conversation" && $0.key == original.id.uuidString })
        #expect(charge.generation == 2 && first.reservations.isEmpty)
        let bytes = try Data(contentsOf: ledgerURL)
        reopened.conversations[0].messages[0].text = String(repeating: "X", count: 9 * 1_024 * 1_024)
        reopened.renameConversation(id: original.id, title: "Reject oversized repair save")
        try await waitUntil { reopened.errorMessage != nil }
        let afterDenied = try await store.conversation(id: original.id)
        expectNoDifference(afterDenied, saved)
        #expect(try Data(contentsOf: ledgerURL) == bytes)
        let created = await reopened.createAgent(name: "Healthy after repair", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(created != nil)
        let agentsURL = root.appending(path: "agents.json"), agentsBytes = try Data(contentsOf: agentsURL), finalQuotaBytes = try Data(contentsOf: ledgerURL)
        let denied = await reopened.createAgent(name: "Oversized after repair", summary: "", instructions: String(repeating: "X", count: 9 * 1_024 * 1_024), providerID: "fixture", modelID: "test")
        #expect(denied == nil)
        #expect(try Data(contentsOf: agentsURL) == agentsBytes)
        #expect(try Data(contentsOf: ledgerURL) == finalQuotaBytes)
        #expect(try snapshot(root).reservations.isEmpty)
    }

    @Test(arguments: ["missing-table", "oversized-record"])
    func failedCanonicalInventoryPreservesNativeQuotaAndReportsTheFailure(fault: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-inventory-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(title: "Original inventory", messages: [
            .init(role: .user, text: "Accepted original input", createdAt: date),
            .init(role: .assistant, text: "Completed original reply", createdAt: date)
        ], updatedAt: date)
        let peer = Conversation(title: "Peer inventory", messages: [.init(role: .user, text: "Keep peer input", createdAt: date)], updatedAt: date)
        try await store.save([original, peer], activityAt: date)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.conversations = [original, peer]
        await model.reconcileQuota()
        let before = try snapshot(root), usage = model.quotaUsage
        let ledgerURL = root.appending(path: "quota/storage-quota-v1.json"), bytes = try Data(contentsOf: ledgerURL)
        if fault == "missing-table" {
            var database: OpaquePointer?
            try #require(sqlite3_open_v2(root.appending(path: "conversations.sqlite3").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            defer { sqlite3_close(database) }
            try #require(sqlite3_exec(database, "DROP TABLE conversations", nil, nil, nil) == SQLITE_OK)
        } else {
            var oversized = original
            oversized.messages[0].text = String(repeating: "X", count: 9 * 1_024 * 1_024)
            try await store.upsert(oversized, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
        }
        await model.reconcileQuota()
        let failed = try snapshot(root)
        expectNoDifference(failed.records, before.records)
        expectNoDifference(failed.reservations, before.reservations)
        expectNoDifference(model.quotaUsage, usage)
        #expect(try Data(contentsOf: ledgerURL) == bytes)
        #expect(model.errorMessage != nil && model.errorMessage == model.startupBanner)
        if fault == "oversized-record" {
            let storedPeer = try await store.conversation(id: peer.id)
            expectNoDifference(storedPeer, peer)
        }
    }

    @Test(arguments: ["letters", "numeric"], [false, true])
    func inventoryAndNativeSavesUseOneConversationIdentity(kind: String, legacyLowercase: Bool) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-identity-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), date = Date(timeIntervalSince1970: 1_000)
        let id = try #require(UUID(uuidString: kind == "letters" ? "AAAA0000-0000-4000-8000-000000000071" : "07100000-0000-4000-8000-000000000071"))
        var original = Conversation(id: id, title: "Before inventory", messages: [
            .init(role: .user, text: "Accepted original input", createdAt: date),
            .init(role: .assistant, text: "Completed original reply", createdAt: date.addingTimeInterval(1), transcriptCards: [
                .init(lifecycle: .approved, createdAt: date, updatedAt: date,
                    payload: .autoReview(.init(reviewID: "original-approved-review", title: "Completed decision")))
            ])
        ], updatedAt: date.addingTimeInterval(1))
        DirectMessageAddressing.assignMissing(in: &original)
        let other = Conversation(id: try #require(UUID(uuidString: "07100000-0000-4000-8000-000000000072")),
            title: "Unrelated inventory", messages: [.init(role: .user, text: "Keep unrelated input", createdAt: date)], updatedAt: date)
        try await store.save([original, other], activityAt: date)
        if legacyLowercase {
            let ledger = try StorageQuotaLedger.live(dataRoot: root)
            let reservation = try await ledger.reserve(.init(scope: "conversation", key: id.uuidString.lowercased(),
                byteCount: Int64(try JSONEncoder().encode(original).count), generation: 5))
            _ = try await ledger.commit(reservation.id)
        }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.conversations = [original, other]
        await model.reconcileQuota()
        let canonicalKeys = Set([id.uuidString, other.id.uuidString])
        func assertIdentity(_ value: LedgerSnapshot, generation: UInt64) {
            let rows = value.records.values.filter { $0.scope == "conversation" }
            expectNoDifference(Set(rows.map(\.key)), canonicalKeys)
            expectNoDifference(rows.count, 2)
            expectNoDifference(rows.first { $0.key == id.uuidString }?.generation, generation)
            if id.uuidString != id.uuidString.lowercased() {
                expectNoDifference(rows.first { $0.key == id.uuidString.lowercased() }, nil)
            }
            expectNoDifference(value.reservations.count, 0)
        }
        let initial = try snapshot(root)
        assertIdentity(initial, generation: 1)
        let originalOtherRecord = try #require(initial.records.values.first { $0.scope == "conversation" && $0.key == other.id.uuidString })
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        for (title, generation) in [("First canonical save", UInt64(2)), ("Second canonical save", UInt64(3))] {
            model.renameConversation(id: id, title: title)
            let current = try #require(model.conversations.first { $0.id == id })
            let bytes = Int64(try encoder.encode(current).count)
            try await waitUntil {
                let ledger = try snapshot(root), saved = try await store.conversation(id: id)
                return saved?.title == title && ledger.reservations.isEmpty
                    && ledger.records.values.contains { $0.scope == "conversation" && $0.key == id.uuidString && $0.byteCount == bytes }
            }
            let value = try snapshot(root)
            assertIdentity(value, generation: generation)
            expectNoDifference(value.records.values.first { $0.scope == "conversation" && $0.key == other.id.uuidString }, originalOtherRecord)
            let saved = try #require(try await store.conversation(id: id)), untouched = try await store.conversation(id: other.id)
            expectNoDifference(saved.messages, original.messages); expectNoDifference(untouched, other)
            #expect(model.errorMessage == nil)
        }
        await model.reconcileQuota()
        assertIdentity(try snapshot(root), generation: 1)
        model.renameConversation(id: id, title: "Save after inventory refresh")
        let current = try #require(model.conversations.first { $0.id == id }), bytes = Int64(try encoder.encode(current).count)
        try await waitUntil {
            let value = try snapshot(root)
            return value.reservations.isEmpty && value.records.values.contains {
                $0.scope == "conversation" && $0.key == id.uuidString && $0.byteCount == bytes
            }
        }
        assertIdentity(try snapshot(root), generation: 2)
        let reopened = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await reopened.conversation(id: id)), untouched = try await reopened.conversation(id: other.id)
        expectNoDifference(saved.title, "Save after inventory refresh")
        expectNoDifference(saved.messages, original.messages); expectNoDifference(untouched, other)
        let replica = try await reopened.subscribeTranscript(conversationID: id)
        expectNoDifference(replica.snapshot.messages, original.messages)
        #expect(model.errorMessage == nil)
    }
}
