import Foundation
import FiliconDomain
import FiliconPersistence

/// Projects only saved branch edges. Ordinary replies remain on the timeline.
/// Ambiguous IDs, missing roots, and cycles never become navigable threads.
struct DirectThreadProjection {
    private enum Resolution { case root(UUID), invalid }
    struct CountInput: Equatable {
        let id: UUID
        let branched: Bool
        let parentID: UUID?
        let validRoot: Bool
    }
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
                    if Self.isEligibleRoot(parent) {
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

    private static func isEligibleRoot(_ message: ChatMessage) -> Bool {
        !message.branched && (message.role == .user || message.role == .assistant)
            && (message.text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) } || !message.attachments.isEmpty || message.remoteAttachment != nil || message.remoteImages != nil)
    }

    static func countInputs(messages: [ChatMessage]) -> [CountInput] {
        messages.map { .init(id: $0.id, branched: $0.branched, parentID: $0.replyToMessageID, validRoot: isEligibleRoot($0)) }
    }

    /// Overlay the current window (including unsaved edits and deletions) on
    /// the durable graph. Only a unique, visible and valid root gets a count.
    static func completeReplyCounts(messages: [ChatMessage], loadedIDs: Set<UUID>, edges: [MessageBranchEdge]) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for root in completeReplyRoots(messages: messages, loadedIDs: loadedIDs, edges: edges).values {
            counts[root, default: 0] += 1
        }
        return counts
    }

    /// Resolves the same graph for targeted hydration without reading unrelated
    /// message bodies. Missing and locally deleted nodes never become roots.
    static func completeReplyRoots(messages: [ChatMessage], loadedIDs: Set<UUID>, edges: [MessageBranchEdge]) -> [UUID: UUID] {
        let currentGroups = Dictionary(grouping: messages, by: \.id)
        let current = currentGroups.compactMapValues { $0.count == 1 ? $0[0] : nil }
        let parents = branchParents(groups: currentGroups, current: current, loadedIDs: loadedIDs, edges: edges)
        let roots = Set(current.values.filter(isEligibleRoot).map(\.id))
        var resolved: [UUID: Resolution] = [:], rootsByMessage: [UUID: UUID] = [:]
        for id in parents.keys {
            var path: [UUID] = [], seen: Set<UUID> = [], cursor = id
            var result: Resolution = .invalid
            while true {
                if let cached = resolved[cursor] { result = cached; break }
                guard seen.insert(cursor).inserted, let entry = parents[cursor], let parent = entry else { break }
                path.append(cursor)
                if parents[parent] == nil {
                    if roots.contains(parent) { result = .root(parent) }
                    break
                }
                cursor = parent
            }
            for visited in path { resolved[visited] = result }
            if case .root(let root) = result { rootsByMessage[id] = root }
        }
        return rootsByMessage
    }

    private static func branchParents(groups: [UUID: [ChatMessage]], current: [UUID: ChatMessage],
                                      loadedIDs: Set<UUID>, edges: [MessageBranchEdge]) -> [UUID: UUID?] {
        let edgeGroups = Dictionary(grouping: edges, by: \.id)
        var parents: [UUID: UUID?] = [:]
        for (id, entries) in edgeGroups where entries.count == 1 && !loadedIDs.contains(id) && groups[id] == nil {
            parents[id] = .some(entries[0].parentID)
        }
        for (id, message) in current where message.branched {
            parents[id] = .some(message.replyToMessageID)
        }
        return parents
    }

    /// A terminal ID may be an unloaded root. The database must validate and
    /// read it before it is displayed or used for a thread.
    static func candidateRoot(containing messageID: UUID, messages: [ChatMessage], loadedIDs: Set<UUID>, edges: [MessageBranchEdge]) -> UUID? {
        let groups = Dictionary(grouping: messages, by: \.id)
        let current = groups.compactMapValues { $0.count == 1 ? $0[0] : nil }
        let parents = branchParents(groups: groups, current: current, loadedIDs: loadedIDs, edges: edges)
        var cursor = messageID, seen: Set<UUID> = []
        while seen.insert(cursor).inserted, let entry = parents[cursor], let parent = entry {
            if parents[parent] != nil { cursor = parent; continue }
            if let group = groups[parent] {
                return group.count == 1 && isEligibleRoot(group[0]) ? parent : nil
            }
            return loadedIDs.contains(parent) ? nil : parent
        }
        return nil
    }

    /// Keep unresolvable and actionable rows visible until their root or
    /// interaction is available. Finished plain branch rows live in the panel.
    func mainTimeline(from messages: [ChatMessage]) -> [ChatMessage] {
        messages.filter { message in
            guard rootsByMessage[message.id] != nil else { return true }
            return message.deliveryStatus != .succeeded || !message.toolActivities.isEmpty || !message.transcriptCards.isEmpty
        }
    }
}
