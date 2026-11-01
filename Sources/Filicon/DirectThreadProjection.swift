import Foundation
import FiliconDomain

/// Projects only saved branch edges. Ordinary replies remain on the timeline.
/// Ambiguous IDs, missing roots, and cycles never become navigable threads.
struct DirectThreadProjection {
    private enum Resolution { case root(UUID), invalid }
    private let descendants: [UUID: [ChatMessage]]
    private let rootsByMessage: [UUID: UUID]

    init(messages: [ChatMessage]) {
        let grouped = Dictionary(grouping: messages, by: \.id)
        let unique = grouped.compactMapValues { $0.count == 1 ? $0[0] : nil }
        var resolved: [UUID: Resolution] = [:]
        var descendants: [UUID: [ChatMessage]] = [:]
        var rootsByMessage: [UUID: UUID] = [:]
        for entry in messages where entry.branched && unique[entry.id] != nil {
            var path: [UUID] = [], seen: Set<UUID> = [], cursor = entry.id
            var resolution: Resolution = .invalid
            while true {
                if let cached = resolved[cursor] { resolution = cached; break }
                guard seen.insert(cursor).inserted, let current = unique[cursor], current.branched,
                      let parentID = current.replyToMessageID, let parent = unique[parentID] else { break }
                path.append(cursor)
                if !parent.branched {
                    if (parent.role == .user || parent.role == .assistant),
                       !parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !parent.attachments.isEmpty || parent.remoteAttachment != nil || parent.remoteImages != nil {
                        resolution = .root(parentID)
                    }
                    break
                }
                cursor = parentID
            }
            for id in path { resolved[id] = resolution }
            if case .root(let root) = resolution {
                rootsByMessage[entry.id] = root
                descendants[root, default: []].append(entry)
            }
        }
        self.descendants = descendants
        self.rootsByMessage = rootsByMessage
    }

    func replies(to rootID: UUID) -> [ChatMessage] { descendants[rootID] ?? [] }
    func root(containing messageID: UUID) -> UUID? { rootsByMessage[messageID] }

    /// Keep unresolvable and actionable rows visible until their root or
    /// interaction is available. Finished plain branch rows live in the panel.
    func mainTimeline(from messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { message in
            guard rootsByMessage[message.id] != nil else { return true }
            return message.deliveryStatus != .succeeded || !message.toolActivities.isEmpty || !message.transcriptCards.isEmpty
        }
    }
}
