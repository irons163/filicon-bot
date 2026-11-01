import Foundation
import FiliconDomain

/// Selection generations are deliberately independent from persistence fences:
/// fences stabilize a DB walk, while generations reject a completed walk after
/// the user has switched away (or begun a newer refresh of the same chat).
struct ConversationLoadTicket: Equatable, Sendable {
    let conversationID: UUID
    let generation: Int
}

struct ConversationLoadFence: Equatable, Sendable {
    private(set) var generation = 0

    mutating func begin(conversationID: UUID) -> ConversationLoadTicket {
        generation += 1
        return .init(conversationID: conversationID, generation: generation)
    }

    func accepts(_ ticket: ConversationLoadTicket, selectedConversationID: UUID?) -> Bool {
        ticket.generation == generation && ticket.conversationID == selectedConversationID
    }
}

enum ConversationPageMergeError: LocalizedError {
    case inconsistentOrder
    var errorDescription: String? { l10n("Conversation unavailable") }
}

enum ConversationPageMerge {
    /// Older pages are prepended. Existing values win at an overlap boundary,
    /// preserving streamed text or other local edits while eliminating duplicates.
    static func older(_ older: [ChatMessage], into existing: [ChatMessage]) -> [ChatMessage] {
        let existingIDs = Set(existing.map(\.id))
        return older.filter { !existingIDs.contains($0.id) } + existing
    }

    /// Merge sparse stored rows without moving or overwriting the live window.
    /// Locally new rows keep their relative order and remain after any newly
    /// inserted stored rows at their nearest saved boundary.
    static func ordered(_ incoming: [ChatMessage], into existing: [ChatMessage], ordinals: [UUID: Int]) -> [ChatMessage]? {
        let existingIDs = Set(existing.map(\.id))
        guard existingIDs.count == existing.count else { return nil }
        var seen = existingIDs
        let additional = incoming.filter { seen.insert($0.id).inserted }
        guard additional.allSatisfy({ ordinals[$0.id] != nil }) else { return nil }
        let savedExisting = existing.compactMap { ordinals[$0.id] }
        guard zip(savedExisting, savedExisting.dropFirst()).allSatisfy({ $0.0 <= $0.1 }) else { return nil }
        let sorted = additional.sorted { ordinals[$0.id]! < ordinals[$1.id]! }
        var result: [ChatMessage] = [], unpositioned: [ChatMessage] = []
        var next = 0
        for message in existing {
            guard let ordinal = ordinals[message.id] else { unpositioned.append(message); continue }
            while next < sorted.count, ordinals[sorted[next].id]! < ordinal {
                result.append(sorted[next]); next += 1
            }
            result.append(contentsOf: unpositioned); unpositioned.removeAll(keepingCapacity: true)
            result.append(message)
        }
        if next < sorted.count { result.append(contentsOf: sorted[next...]) }
        result.append(contentsOf: unpositioned)
        return result
    }

    /// A newly selected chat replaces its prior window with the latest page.
    /// Broken/corrupt duplicate rows are still collapsed deterministically.
    static func latest(_ messages: [ChatMessage]) -> [ChatMessage] {
        var seen: Set<UUID> = []
        return messages.filter { seen.insert($0.id).inserted }
    }
}
