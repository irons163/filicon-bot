import Foundation

/// The callback runs on the network delegate queue. Invalidation is synchronous
/// so another authorized handoff cannot pass after a change has been observed.
final class MCPModernToolsSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private let id: Int
    private let fence: MCPReplyFence
    private let ready: MCPInteractionDeadline<Void>
    private let requested: Set<String>
    private let requestedResources: Set<String>
    private let changes: MCPContentChangeFeed?
    private var acknowledged = false
    private var honored: Set<String> = []
    private var honoredResources: Set<String> = []

    init(id: Int, fence: MCPReplyFence, ready: MCPInteractionDeadline<Void>,
         requested: Set<String> = ["toolsListChanged"], requestedResources: Set<String> = [],
         changes: MCPContentChangeFeed? = nil) {
        self.id = id; self.fence = fence; self.ready = ready; self.requested = requested
        self.requestedResources = requestedResources; self.changes = changes
    }

    func hasAcknowledged() -> Bool { lock.lock(); defer { lock.unlock() }; return acknowledged }
    func honors(_ flag: String) -> Bool { lock.lock(); defer { lock.unlock() }; return acknowledged && honored.contains(flag) }
    func honorsResource(_ uri: String) -> Bool { lock.lock(); defer { lock.unlock() }; return acknowledged && honoredResources.contains(uri) }

    func receive(_ data: Data?) throws {
        guard let data else { return }
        do {
            let value = try JSONDecoder().decode(MCPJSONValue.self, from: data)
            guard let object = value.objectValue, object["jsonrpc"] == .string("2.0") else {
                throw MCPError.malformedMessage("Invalid subscription message")
            }
            if object["id"] == .number(Double(id)), let result = object["result"]?.objectValue,
               object["method"] == nil, object["error"] == nil,
               result["_meta"]?.objectValue?["io.modelcontextprotocol/subscriptionId"] == .number(Double(id)),
               result["resultType"] == .string("complete"), hasAcknowledged() {
                throw MCPError.unavailable("MCP subscription ended; refresh the tool catalog.")
            }
            let params = object["params"]?.objectValue
            guard object["id"] == nil, object["result"] == nil, object["error"] == nil,
                  let method = object["method"]?.stringValue,
                  params?["_meta"]?.objectValue?["io.modelcontextprotocol/subscriptionId"] == .number(Double(id)) else {
                throw MCPError.malformedMessage("Invalid subscription correlation")
            }
            let flags = params?["notifications"]?.objectValue
            var acceptedResources = Set<String>()
            var validResources = true
            if let item = flags?["resourceSubscriptions"] {
                if let values = item.arrayValue {
                    for value in values {
                        guard let uri = value.stringValue, requestedResources.contains(uri), acceptedResources.insert(uri).inserted else {
                            validResources = false; break
                        }
                    }
                } else { validResources = false }
            }
            lock.lock(); let wasAcknowledged = acknowledged
            if !wasAcknowledged && method == "notifications/subscriptions/acknowledged",
               let flags, validResources,
               flags.allSatisfy({ $0.key == "resourceSubscriptions" || ($0.value == .bool(false)) || ($0.value == .bool(true) && requested.contains($0.key)) }) {
                honored = Set(flags.compactMap { $0.value == .bool(true) ? $0.key : nil })
                honoredResources = acceptedResources
                if !requested.contains("toolsListChanged") || honored.contains("toolsListChanged") { acknowledged = true }
            }
            let isAcknowledged = acknowledged, accepted = honored, resourceURIs = honoredResources; lock.unlock()
            if !wasAcknowledged {
                guard isAcknowledged else { throw MCPError.capabilityUnavailable("MCP server did not acknowledge tool changes.") }
                ready.succeedCancellingWork(())
                return
            }
            if method == "notifications/tools/list_changed", accepted.contains("toolsListChanged") { throw MCPError.toolCatalogChanged }
            if method == "notifications/resources/list_changed", accepted.contains("resourcesListChanged") {
                changes?.changed(.resources); return
            }
            if method == "notifications/prompts/list_changed", accepted.contains("promptsListChanged") {
                changes?.changed(.prompts); return
            }
            if method == "notifications/resources/updated", let uri = params?["uri"]?.stringValue,
               resourceURIs.contains(uri) {
                try changes?.resourceUpdated(uri: uri); return
            }
            throw MCPError.malformedMessage("Unexpected subscription notification")
        } catch let error as MCPError {
            fence.invalidate(); ready.cancel(error: error); throw error
        } catch {
            let reason = MCPError.malformedMessage("Invalid subscription message")
            fence.invalidate(); ready.cancel(error: reason); throw reason
        }
    }
}
