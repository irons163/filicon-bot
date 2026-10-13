import CSQLite
import FiliconDomain
import Foundation
import Testing

/// A real SQLite writer lock held before the native approval-card save starts.
/// Reads use this same transaction; no alternate repository writes are injected.
@MainActor final class SidebarApprovalWriteHold {
    private enum Failure: Error { case open, lock, read }
    private var database: OpaquePointer?
    private(set) var isHolding = false
    private var didHold = false

    init(databaseURL: URL) throws {
        guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            database = nil
            throw Failure.open
        }
        guard sqlite3_busy_timeout(database, 2_000) == SQLITE_OK else { close(); throw Failure.open }
    }
    func hold() throws {
        guard !didHold else { return }
        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure.lock }
        didHold = true; isHolding = true
    }
    func containsReview(_ id: String) throws -> Bool {
        try reviewCard(id) != nil
    }
    func reviewCard(_ id: String) throws -> TranscriptCard? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT transcript_cards_json FROM messages", -1, &statement, nil) == SQLITE_OK else { throw Failure.read }
        defer { sqlite3_finalize(statement) }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw Failure.read }
            let cards = try JSONDecoder().decode([TranscriptCard].self, from: Data(String(cString: text).utf8))
            if let card = cards.first(where: { if case .autoReview(let value) = $0.payload { return value.reviewID == id }; return false }) { return card }
        }
    }
    func release() {
        if isHolding { #expect(sqlite3_exec(database, "ROLLBACK", nil, nil, nil) == SQLITE_OK); isHolding = false }
    }
    func close() {
        release()
        if let database { #expect(sqlite3_close(database) == SQLITE_OK); self.database = nil }
    }
}
