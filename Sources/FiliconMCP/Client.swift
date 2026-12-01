import Foundation
import CryptoKit

public protocol MCPConnection: Sendable {
    func connect() async throws
    func listTools() async throws -> [MCPToolDescriptor]
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult
    func listResources() async throws -> [MCPResourceDescriptor]
    func readResource(uri: String) async throws -> MCPResourceResult
    func close() async
}

public protocol MCPInteractiveConnection: MCPConnection {
    func callTool(name: String, arguments: MCPJSONValue,
                  serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPToolResult
}

/// The authority must be enforced at the actual request and retry handoff.
public protocol MCPInteractiveResourceConnection: MCPConnection {
    func readResource(uri: String, authority: MCPReplyAuthority,
                      serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPResourceResult
}

/// Listing authority must be checked at each network or process handoff.
public protocol MCPGuardedResourceConnection: MCPConnection {
    func listResources(authority: MCPReplyAuthority) async throws -> [MCPResourceDescriptor]
}

/// Implementations enforce authority at every prompt request and retry handoff.
public protocol MCPGuardedPromptConnection: MCPConnection {
    func listPrompts(authority: MCPReplyAuthority) async throws -> [MCPPromptDescriptor]
    func getPrompt(name: String, arguments: [String: String], authority: MCPReplyAuthority,
                   serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPPromptResult
}

/// Completion implementations enforce authority at the actual I/O handoff.
public protocol MCPGuardedCompletionConnection: MCPConnection {
    func supportsArgumentCompletion() async -> Bool
    func completeArgument(reference: MCPCompletionReference, name: String, value: String,
                          context: [String: String], authority: MCPReplyAuthority) async throws -> MCPCompletionResult
}

public extension MCPGuardedCompletionConnection {
    /// Custom implementations that conform without an availability probe retain their existing behavior.
    func supportsArgumentCompletion() async -> Bool { true }
}

/// The listing authority must be checked at each request handoff.
public protocol MCPGuardedResourceTemplateConnection: MCPConnection {
    func listResourceTemplates(authority: MCPReplyAuthority) async throws -> [MCPResourceTemplateDescriptor]
}

public protocol MCPConnectionHealthChecking: MCPConnection {
    func checkHealth() async throws
}

public protocol MCPConnectionRetirementObserving: MCPConnection {
    func retirementFence() async -> MCPReplyFence?
}

/// Guards an acquired tool catalog against notification-delivery boundaries.
/// If live monitoring is unavailable, the implementation must recheck the
/// original descriptors using the supplied authority before a tool handoff.
public protocol MCPConnectionToolCatalogGuarding: MCPConnection {
    func toolCatalogFence() async -> MCPReplyFence?
    func verifyToolCatalog(_ expected: [MCPToolDescriptor], authority: MCPReplyAuthority) async throws
}

public protocol MCPConnectionContentChangeObserving: MCPConnection {
    func contentListFence(_ kind: MCPContentListKind) async -> MCPReplyFence
}

public protocol MCPConnectionListMonitoringStatus: MCPConnection {
    /// Nil means the custom connection does not provide a reliable status.
    func listMonitoringAvailable(_ kind: MCPContentListKind) async -> Bool?
}

public protocol MCPConnectionResourceUpdateWatching: MCPConnection {
    func watchResource(uri: String, authority: MCPReplyAuthority) async throws -> MCPResourceUpdateLease?
}

/// Releases its local fence synchronously; the matching remote subscription is
/// released asynchronously when its last consumer stops watching.
public final class MCPResourceUpdateLease: @unchecked Sendable {
    public let fence: MCPReplyFence
    private let watch: MCPResourceChangeWatch
    private let lock = NSLock()
    private var release: (@Sendable () -> Void)?
    public init(watch: MCPResourceChangeWatch, release: @escaping @Sendable () -> Void) {
        self.watch = watch; self.fence = watch.fence; self.release = release
    }
    public func cancel() {
        watch.cancel()
        lock.lock(); let action = release; release = nil; lock.unlock()
        action?()
    }
    deinit { cancel() }
}

/// Guarded connections must enforce the authority at the actual send boundary.
public protocol MCPGuardedConnection: MCPConnection {
    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult
}

/// Separates cancellation of an already-created remote task from cancellation
/// of the local call. Both authorities still include account, configuration,
/// discovery and transport revocation fences.
protocol MCPTaskCancellationConnection: MCPGuardedConnection {
    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  cancellationAuthority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult
}

public actor MCPClient: MCPInteractiveConnection, MCPInteractiveResourceConnection, MCPGuardedResourceConnection, MCPGuardedPromptConnection, MCPGuardedCompletionConnection, MCPGuardedResourceTemplateConnection, MCPTaskCancellationConnection, MCPConnectionHealthChecking, MCPConnectionRetirementObserving, MCPConnectionContentChangeObserving, MCPConnectionResourceUpdateWatching, MCPConnectionListMonitoringStatus, MCPConnectionToolCatalogGuarding {
    public enum Mode: Sendable { case modern, legacy }
    private let serverIdentifier: String
    private var transport: any MCPTransport
    private var nextID = 1
    private let connectionGate = MCPConfigurationMutationGate()
    private(set) public var mode: Mode?
    private var connected = false
    private var serverCapabilities: [String: MCPJSONValue]?
    private var completionRequestTimes: [ContinuousClock.Instant] = []
    private var toolHeaderMappings: [String: MCPHTTPParameterHeaders]?
    private var toolHeaderFence = MCPReplyFence()
    private var toolHeaderGeneration: UInt64 = 0
    private(set) var supportsElicitationForm: Bool
    private let supportsModernStdioForm: Bool
    private let supportsLegacyStdioForm: Bool
    private let supportsElicitationURL: Bool
    private let connectionFence = MCPReplyFence()
    private let contentChanges = MCPContentChangeFeed()
    private let resourceWatchGate = MCPConfigurationMutationGate()
    private var resourceWatchHolders: [String: Set<UUID>] = [:]
    private var modernResourceWatchIDs: [String: Int] = [:]

    /// Set `supportsElicitationURL` only when the host's handler displays the
    /// complete URL and origin, obtains explicit consent before opening it, and
    /// orders navigation against request cancellation and authority revocation.
    /// Accepting the request is not evidence that the out-of-band action finished.
    public init(serverIdentifier: String, transport: any MCPTransport, supportsElicitationForm: Bool = false,
                supportsModernStdioForm: Bool = false, supportsLegacyStdioForm: Bool = false,
                supportsElicitationURL: Bool = false) {
        self.serverIdentifier = serverIdentifier; self.transport = transport
        // The generic option previously did not enable stdio interactions; keep
        // the legacy wire capability explicitly opt-in for custom clients.
        let httpForm = supportsElicitationForm && transport is any MCPInteractiveTransport && !(transport is MCPStdioTransport)
        let modernStdioForm = supportsModernStdioForm && transport is MCPStdioTransport
        let legacyStdioForm = supportsLegacyStdioForm && transport is MCPStdioTransport
        self.supportsElicitationForm = httpForm
        self.supportsModernStdioForm = modernStdioForm
        self.supportsLegacyStdioForm = legacyStdioForm
        self.supportsElicitationURL = supportsElicitationURL && (httpForm || modernStdioForm || legacyStdioForm)
            && transport is any MCPTransportRetirementObserving
    }

    public func connect() async throws {
        try await connectionGate.run { [self] in try await connectSerially() }
    }

    private func connectSerially() async throws {
        guard !connected else { return }
        await (transport as? any MCPTransportContentChangeTracking)?.setContentChangeFeed(contentChanges)
        if let stdio = transport as? MCPStdioTransport {
            try await connectStdio(stdio)
            return
        }
        if let http = transport as? MCPHTTPTransport, await http.supportsModernNegotiation {
            try await connectHTTP()
            return
        }
        if transport is MCPLegacyCompatibleTransport {
            try await connectHTTP()
            return
        }
        // Preserve the existing HTTP and custom-transport handshake until their
        // version negotiation and HTTP error-body handling are updated together.
        do { try await legacyInitialize(); return }
        catch let error as MCPError {
            if Task.isCancelled { throw MCPError.cancelled }
            if let transport = transport as? MCPLegacyCompatibleTransport, await transport.usesOldSSE() { throw error }
            switch error {
            case .rpc(code: -32601, _), .http(status: 400), .http(status: 404), .http(status: 405): break
            default: throw error
            }
        } catch is CancellationError { throw MCPError.cancelled }
        do {
            let response = try await rawRequest(method: "server/discover", params: modernMeta(), timeout: .seconds(3))
            if let error = response.error {
                if let versions = error.data?.objectValue?["supportedVersions"]?.arrayValue?.compactMap(\.stringValue), !versions.contains(MCPProtocol.current) { throw MCPError.unsupportedProtocol(versions.joined(separator: ", ")) }
                throw MCPError.rpc(code: error.code, message: error.message)
            }
            guard response.result?.objectValue?["supportedVersions"]?.arrayValue?.compactMap(\.stringValue).contains(MCPProtocol.current) == true else { throw MCPError.unsupportedProtocol("server/discover did not advertise \(MCPProtocol.current)") }
            try MCPReplyAuthority().adding(connectionFence).commit {}
            serverCapabilities = response.result?.objectValue?["capabilities"]?.objectValue
            mode = .modern; connected = true
        } catch let error as MCPError {
            if Task.isCancelled { throw MCPError.cancelled }
            switch error {
            case .unsupportedProtocol, .cancelled, .http(status: 401), .http(status: 403), .unsafeRedirect: throw error
            default: break
            }
            throw error
        } catch is CancellationError { throw MCPError.cancelled }
        catch { throw error }
    }

    private func connectHTTP() async throws {
        let response: MCPRPCResponse
        do {
            response = try await rawRequest(method: "server/discover", params: modernMeta(), timeout: .seconds(10))
        } catch let error as MCPError {
            try Task.checkCancellation()
            switch error {
            case .http(status: 400), .http(status: 404), .http(status: 405):
                try await legacyInitialize()
                return
            default: throw error
            }
        }
        try Task.checkCancellation()
        if let error = response.error {
            if error.code == -32601 || Self.explicitlyOffersLegacy(error) {
                try await legacyInitialize()
                return
            }
            if error.code == -32022 {
                let versions = error.data?.objectValue?["supported"]?.arrayValue?.compactMap(\.stringValue) ?? []
                throw MCPError.unsupportedProtocol(versions.isEmpty ? "server rejected the requested version" : versions.joined(separator: ", "))
            }
            throw MCPError.rpc(code: error.code, message: String(error.message.prefix(2_000)))
        }
        guard let result = response.result?.objectValue,
              result["resultType"] == nil || result["resultType"] == .string("complete"),
              let versions = result["supportedVersions"]?.arrayValue,
              versions.allSatisfy({ $0.stringValue != nil }),
              versions.contains(.string(MCPProtocol.current)) else {
            throw MCPError.unsupportedProtocol("server/discover did not advertise \(MCPProtocol.current)")
        }
        let notifications = modernListChangeNotifications(result["capabilities"]?.objectValue)
        if !notifications.isEmpty {
            let id = nextID; nextID += 1
            var params = modernMeta().objectValue ?? [:]
            params["notifications"] = .object(notifications)
            let rpc = MCPRPCRequest(id: id, method: "subscriptions/listen", params: .object(params))
            if let http = transport as? MCPHTTPTransport { try await http.startModernToolsSubscription(rpc) }
            else if let compatible = transport as? MCPLegacyCompatibleTransport { try await compatible.startModernToolsSubscription(rpc) }
        }
        try MCPReplyAuthority().adding(connectionFence).commit {}
        serverCapabilities = result["capabilities"]?.objectValue
        mode = .modern; connected = true
    }

    private func connectStdio(_ stdio: MCPStdioTransport) async throws {
        let id = nextID; nextID += 1
        let response: MCPRPCResponse
        do {
            response = try await stdio.discoverProbe(.init(id: id, method: "server/discover", params: modernMeta()), timeout: .seconds(3))
        } catch MCPError.timeout {
            try Task.checkCancellation()
            try await legacyInitialize()
            return
        } catch {
            try Task.checkCancellation()
            guard let replacement = try await stdio.replacementAfterProbeExit() else { throw error }
            try Task.checkCancellation()
            try MCPReplyAuthority().adding(connectionFence).commit {}
            transport = replacement
            await replacement.setContentChangeFeed(contentChanges)
            try await legacyInitialize()
            return
        }
        try Task.checkCancellation()
        if let error = response.error {
            if error.code == -32022 {
                if Self.explicitlyOffersLegacy(error) {
                    try await legacyInitialize()
                    return
                }
                let versions = error.data?.objectValue?["supported"]?.arrayValue?.compactMap(\.stringValue) ?? []
                throw MCPError.unsupportedProtocol(versions.isEmpty ? "server rejected the requested version" : versions.joined(separator: ", "))
            }
            if error.code == -32020 || error.code == -32021 {
                throw MCPError.rpc(code: error.code, message: String(error.message.prefix(2_000)))
            }
            try await legacyInitialize()
            return
        }
        guard let result = response.result?.objectValue,
              result["resultType"] == nil || result["resultType"] == .string("complete"),
              let versions = result["supportedVersions"]?.arrayValue,
              versions.allSatisfy({ $0.stringValue != nil }),
              versions.contains(.string(MCPProtocol.current)) else {
            throw MCPError.unsupportedProtocol("server/discover did not advertise \(MCPProtocol.current)")
        }
        try await stdio.selectModernWireEra()
        try MCPReplyAuthority().adding(connectionFence).commit {}
        let notifications = modernListChangeNotifications(result["capabilities"]?.objectValue)
        if !notifications.isEmpty {
            let id = nextID; nextID += 1
            var params = modernMeta().objectValue ?? [:]
            params["notifications"] = .object(notifications)
            try await stdio.startModernToolsSubscription(.init(id: id, method: "subscriptions/listen", params: .object(params)))
        }
        try MCPReplyAuthority().adding(connectionFence).commit {}
        serverCapabilities = result["capabilities"]?.objectValue
        mode = .modern; connected = true
    }

    private func modernListChangeNotifications(_ capabilities: [String: MCPJSONValue]?) -> [String: MCPJSONValue] {
        var notifications: [String: MCPJSONValue] = [:]
        for (capability, key) in [("tools", "toolsListChanged"), ("resources", "resourcesListChanged"), ("prompts", "promptsListChanged")] {
            if capabilities?[capability]?.objectValue?["listChanged"] == .bool(true) { notifications[key] = .bool(true) }
        }
        return notifications
    }

    /// A modern version error can name a mutually supported legacy version.
    /// Only a complete, self-consistent offer authorizes a protocol downgrade.
    private nonisolated static func explicitlyOffersLegacy(_ error: MCPRPCErrorObject) -> Bool {
        guard error.code == -32022, let data = error.data?.objectValue,
              data["requested"] == .string(MCPProtocol.current),
              let values = data["supported"]?.arrayValue, !values.isEmpty, values.count <= 32 else { return false }
        let versions = values.compactMap(\.stringValue)
        guard versions.count == values.count, versions.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              Set(versions).count == versions.count else { return false }
        return versions.contains(MCPProtocol.legacy) && !versions.contains(MCPProtocol.current)
    }

    private func legacyInitialize() async throws {
        if let stdio = transport as? MCPStdioTransport {
            try await stdio.selectLegacyWireEra()
            try MCPReplyAuthority().adding(connectionFence).commit {}
        }
        let params: MCPJSONValue = .object([
            "protocolVersion": .string(MCPProtocol.legacy), "capabilities": clientCapabilities(),
            "clientInfo": .object(["name": .string("Filicon"), "version": .string("1")])
        ])
        let response = try await rawRequest(method: "initialize", params: params, timeout: .seconds(10))
        _ = try unwrap(response)
        let version = response.result?.objectValue?["protocolVersion"]?.stringValue
        let isOldSSE = await (transport as? MCPLegacyCompatibleTransport)?.usesOldSSE() ?? false
        guard version == MCPProtocol.legacy || (isOldSSE && version == MCPProtocol.httpSSELegacy) else {
            throw MCPError.unsupportedProtocol(version ?? "missing")
        }
        try await transport.notify(MCPRPCNotification(method: "notifications/initialized"))
        try MCPReplyAuthority().adding(connectionFence).commit {}
        if supportsLegacyStdioForm, let stdio = transport as? MCPStdioTransport {
            try await stdio.enableLegacyInteractions()
            try MCPReplyAuthority().adding(connectionFence).commit {}
        }
        serverCapabilities = response.result?.objectValue?["capabilities"]?.objectValue
        mode = .legacy; connected = true
    }

    public func listTools() async throws -> [MCPToolDescriptor] {
        try await listToolsWithAuthority(nil)
    }

    private func listToolsWithAuthority(_ authority: MCPReplyAuthority?) async throws -> [MCPToolDescriptor] {
        try authority?.commit {}
        try await ensureConnected()
        if mode == .legacy, let stdio = transport as? MCPStdioTransport {
            for _ in 0..<4 {
                try authority?.commit {}
                guard let generation = try await stdio.initialLegacyToolCatalogToken() else { break }
                let result = try await listToolsScoped(authority: authority, updateHeaders: true)
                try Task.checkCancellation()
                try authority?.commit {}
                if try await stdio.commitInitialLegacyToolCatalog(generation) { return result }
            }
            if try await stdio.initialLegacyToolCatalogToken() != nil { throw MCPError.toolCatalogChanged }
        }
        return try await listToolsScoped(authority: authority, updateHeaders: true)
    }

    private func listToolsScoped(authority: MCPReplyAuthority?, updateHeaders: Bool) async throws -> [MCPToolDescriptor] {
        try await ensureConnected(); var cursor: String?, result: [MCPToolDescriptor] = []
        if let serverCapabilities, serverCapabilities["tools"] == nil { return [] }
        let validateHeaders = mode == .modern && (transport is MCPHTTPTransport || transport is MCPLegacyCompatibleTransport)
        if validateHeaders && updateHeaders {
            toolHeaderGeneration &+= 1
            toolHeaderFence.invalidate(); toolHeaderFence = MCPReplyFence()
            toolHeaderMappings = nil
        }
        let generation = toolHeaderGeneration
        var mappings: [String: MCPHTTPParameterHeaders] = [:]
        for _ in 0..<100 {
            var p: [String: MCPJSONValue] = [:]; if let cursor { p["cursor"] = .string(cursor) }
            let value = try await call(method: "tools/list", params: .object(p), authority: authority)
            guard let object = value.objectValue, let items = object["tools"]?.arrayValue else { throw MCPError.malformedMessage("tools/list result") }
            for item in items {
                guard let o = item.objectValue, let name = o["name"]?.stringValue, !name.isEmpty else { throw MCPError.malformedMessage("tool descriptor") }
                if validateHeaders {
                    guard let mapping = try? MCPHTTPParameterHeaders(schema: o["inputSchema"] ?? .object([:])), mappings[name] == nil else { continue }
                    mappings[name] = mapping
                }
                let annotations = o["annotations"].map { MCPToolAnnotations(rawValue: $0) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let digest = Data(SHA256.hash(data: try encoder.encode(item)))
                result.append(MCPToolDescriptor(serverIdentifier: serverIdentifier, name: String(name.prefix(256)),
                    description: boundedSanitize(o["description"]?.stringValue), inputSchema: o["inputSchema"] ?? .object([:]),
                    annotations: annotations, sourceDigest: digest))
            }
            cursor = object["nextCursor"]?.stringValue
            if cursor == nil {
                if validateHeaders && updateHeaders {
                    guard generation == toolHeaderGeneration else { throw MCPError.cancelled }
                    try MCPReplyAuthority().adding(connectionFence).adding(toolHeaderFence).commit {}
                    toolHeaderMappings = mappings
                }
                return result
            }
        }
        throw MCPError.outputLimitExceeded
    }

    public func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult {
        try await callTool(name: name, arguments: arguments, handler: nil, authority: nil)
    }

    public func callTool(name: String, arguments: MCPJSONValue,
                         serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPToolResult {
        try await ensureConnected()
        let enabled = await interactionsEnabled()
        return try await callTool(name: name, arguments: arguments, handler: enabled ? serverRequestHandler : nil, authority: nil)
    }

    public func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                         serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        try await callTool(name: name, arguments: arguments, authority: authority, cancellationAuthority: authority,
                           serverRequestHandler: serverRequestHandler)
    }

    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  cancellationAuthority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        try authority.commit {}
        try Task.checkCancellation()
        try await ensureConnected()
        try authority.commit {}
        try Task.checkCancellation()
        let enabled = await interactionsEnabled()
        let handler = enabled ? serverRequestHandler : nil
        return try await callTool(name: name, arguments: arguments, handler: handler, authority: authority,
                                  cancellationAuthority: cancellationAuthority)
    }

    private func callTool(name: String, arguments: MCPJSONValue, handler: MCPServerRequestHandler?, authority: MCPReplyAuthority?,
                          cancellationAuthority: MCPReplyAuthority? = nil) async throws -> MCPToolResult {
        try await ensureConnected()
        if mode == .legacy, let stdio = transport as? MCPStdioTransport {
            // Direct callers have not published a catalog, and some legacy
            // peers do not implement tools/list. Fence future changes without
            // introducing an unexpected discovery request before their call.
            for _ in 0..<4 {
                try authority?.commit {}
                guard let generation = try await stdio.initialLegacyToolCatalogToken() else { break }
                if try await stdio.commitInitialLegacyToolCatalog(generation) { break }
            }
            if try await stdio.initialLegacyToolCatalogToken() != nil { throw MCPError.toolCatalogChanged }
        }
        var headers: [String: String] = [:]
        var callAuthority = authority
        if mode == .modern && (transport is MCPHTTPTransport || transport is MCPLegacyCompatibleTransport) {
            if toolHeaderMappings == nil { _ = try await listTools() }
            guard let mapping = toolHeaderMappings?[name] else { throw MCPError.unknownTool(name) }
            headers = try mapping.extract(from: arguments)
            callAuthority = (authority ?? MCPReplyAuthority()).adding(toolHeaderFence)
        }
        let cancelAuthority = cancellationAuthority.map { $0.adding(toolHeaderFence) } ?? (authority == nil ? nil : callAuthority)
        let value = try await call(method: "tools/call", params: .object(["name": .string(name), "arguments": arguments]), handler: handler, authority: callAuthority, cancellationAuthority: cancelAuthority, parameterHeaders: headers)
        guard let o = value.objectValue, let items = o["content"]?.arrayValue else { throw MCPError.malformedMessage("tools/call result") }
        let content = try items.prefix(1_000).map(Self.content)
        let encoded = try JSONEncoder().encode(content); guard encoded.count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
        return MCPToolResult(content: content, isError: o["isError"]?.boolValue ?? false)
    }

    public func listResources() async throws -> [MCPResourceDescriptor] {
        try await listResourcesScoped(authority: nil)
    }

    public func listResources(authority: MCPReplyAuthority) async throws -> [MCPResourceDescriptor] {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let effective = authority.adding(connectionFence).adding(fence)
        return try await withTaskCancellationHandler {
            try effective.commit {}
            return try await listResourcesScoped(authority: effective)
        } onCancel: { fence.invalidate() }
    }

    private func listResourcesScoped(authority: MCPReplyAuthority?) async throws -> [MCPResourceDescriptor] {
        try await ensureConnected(); var cursor: String?, result: [MCPResourceDescriptor] = []
        for _ in 0..<100 {
            try Task.checkCancellation()
            try authority?.commit {}
            var p: [String: MCPJSONValue] = [:]; if let cursor { p["cursor"] = .string(cursor) }
            let value = try await call(method: "resources/list", params: .object(p), authority: authority)
            try Task.checkCancellation()
            try authority?.commit {}
            guard let o = value.objectValue, let items = o["resources"]?.arrayValue else { throw MCPError.malformedMessage("resources/list result") }
            guard items.count <= 1_000 - result.count else { throw MCPError.outputLimitExceeded }
            for item in items { guard let x = item.objectValue, let uri = x["uri"]?.stringValue, let name = x["name"]?.stringValue else { throw MCPError.malformedMessage("resource descriptor") }; result.append(.init(uri: uri, name: String(name.prefix(512)), description: boundedSanitize(x["description"]?.stringValue), mimeType: x["mimeType"]?.stringValue)) }
            guard try JSONEncoder().encode(result).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
            cursor = o["nextCursor"]?.stringValue; if cursor == nil { return result }
        }
        throw MCPError.outputLimitExceeded
    }

    public func listResourceTemplates(authority: MCPReplyAuthority) async throws -> [MCPResourceTemplateDescriptor] {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let effective = authority.adding(connectionFence).adding(fence)
        return try await withTaskCancellationHandler {
            try effective.commit {}; try await ensureConnected()
            if let serverCapabilities, serverCapabilities["resources"] == nil {
                throw MCPError.capabilityUnavailable("This MCP server does not advertise resources.")
            }
            var cursor: String?, seen = Set<String>(), uris = Set<String>(), result: [MCPResourceTemplateDescriptor] = []
            for _ in 0..<100 {
                try Task.checkCancellation(); try effective.commit {}
                var params: [String: MCPJSONValue] = [:]
                if let cursor { params["cursor"] = .string(cursor) }
                let value = try await call(method: "resources/templates/list", params: .object(params), authority: effective)
                try Task.checkCancellation(); try effective.commit {}
                guard let object = value.objectValue, let items = object["resourceTemplates"]?.arrayValue else {
                    throw MCPError.malformedMessage("resources/templates/list result")
                }
                guard items.count <= 1_000 - result.count else { throw MCPError.outputLimitExceeded }
                for item in items {
                    guard let descriptor = item.objectValue, let uri = descriptor["uriTemplate"]?.stringValue, !uri.isEmpty,
                          uri.utf8.count <= 8_192, uris.insert(uri).inserted,
                          let name = descriptor["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 8_192,
                          descriptor["title"] == nil || descriptor["title"]?.stringValue != nil,
                          descriptor["description"] == nil || descriptor["description"]?.stringValue != nil,
                          descriptor["mimeType"] == nil || descriptor["mimeType"]?.stringValue != nil else {
                        throw MCPError.malformedMessage("resource template descriptor")
                    }
                    result.append(.init(uriTemplate: uri, name: name, title: descriptor["title"]?.stringValue,
                                        description: descriptor["description"]?.stringValue, mimeType: descriptor["mimeType"]?.stringValue))
                }
                guard try JSONEncoder().encode(result).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
                guard let next = object["nextCursor"] else { return result }
                guard let next = next.stringValue, !next.isEmpty, next.utf8.count <= 8_192, seen.insert(next).inserted else {
                    throw MCPError.malformedMessage("Invalid resource template pagination cursor")
                }
                cursor = next
            }
            throw MCPError.outputLimitExceeded
        } onCancel: { fence.invalidate() }
    }

    public func readResource(uri: String) async throws -> MCPResourceResult {
        try await readResource(uri: uri, handler: nil, authority: nil)
    }

    public func watchResource(uri: String, authority: MCPReplyAuthority) async throws -> MCPResourceUpdateLease? {
        let cancellation = MCPReplyFence()
        return try await withTaskCancellationHandler {
            try await resourceWatchGate.run { [self] in
                try await watchResourceSerially(uri: uri, authority: authority, cancellation: cancellation)
            }
        } onCancel: { cancellation.invalidate() }
    }

    private func watchResourceSerially(uri: String, authority: MCPReplyAuthority,
                                       cancellation: MCPReplyFence) async throws -> MCPResourceUpdateLease? {
        try Task.checkCancellation(); try authority.adding(cancellation).commit {}
        try await ensureConnected()
        guard serverCapabilities?["resources"]?.objectValue?["subscribe"] == .bool(true) else { return nil }
        guard transport is any MCPTransportContentChangeTracking else { return nil }
        let local: MCPResourceChangeWatch
        if mode == .legacy, let monitoring = transport as? any MCPTransportLegacyEventMonitoring {
            guard let candidate = try await monitoring.makeLiveResourceWatch(uri: uri, feed: contentChanges) else { return nil }
            local = candidate
        } else { local = try contentChanges.watchResource(uri: uri) }
        let subscriptionAuthority = authority.adding(connectionFence).adding(cancellation)
        let watchAuthority = subscriptionAuthority.adding(local.fence)
        try Task.checkCancellation(); try watchAuthority.commit {}
        let id = UUID()
        var startedSubscription = false
        if resourceWatchHolders[uri] == nil {
            if mode == .legacy {
                do {
                    _ = try await call(method: "resources/subscribe", params: .object(["uri": .string(uri)]),
                                       authority: watchAuthority)
                } catch {
                    // A cancelled or failed response does not prove whether
                    // the server installed the subscription before failing.
                    await Task { [self] in await stopResourceSubscription(uri: uri) }.value
                    throw error
                }
            } else {
                let subscriptionID = nextID; nextID += 1
                var params = modernMeta().objectValue ?? [:]
                params["notifications"] = .object(["resourceSubscriptions": .array([.string(uri)])])
                let rpc = MCPRPCRequest(id: subscriptionID, method: "subscriptions/listen", params: .object(params))
                let accepted: Bool
                if let http = transport as? MCPHTTPTransport {
                    accepted = try await http.startModernResourceSubscription(rpc, uri: uri, authority: subscriptionAuthority)
                } else if let compatible = transport as? MCPLegacyCompatibleTransport {
                    accepted = try await compatible.startModernResourceSubscription(rpc, uri: uri, authority: subscriptionAuthority)
                } else if let stdio = transport as? MCPStdioTransport {
                    accepted = try await stdio.startModernResourceSubscription(rpc, uri: uri, authority: subscriptionAuthority)
                } else { return nil }
                guard accepted else { return nil }
                modernResourceWatchIDs[uri] = subscriptionID
            }
            startedSubscription = true
        }
        do {
            try Task.checkCancellation()
            try watchAuthority.commit { resourceWatchHolders[uri, default: []].insert(id) }
        } catch {
            if startedSubscription {
                await Task { [self] in await stopResourceSubscription(uri: uri) }.value
            }
            throw error
        }
        return MCPResourceUpdateLease(watch: local) { [weak self] in
            Task { await self?.releaseResourceWatch(uri: uri, id: id) }
        }
    }

    private func releaseResourceWatch(uri: String, id: UUID) async {
        try? await resourceWatchGate.run { [self] in
            await releaseResourceWatchSerially(uri: uri, id: id)
        }
    }

    private func releaseResourceWatchSerially(uri: String, id: UUID) async {
        guard resourceWatchHolders[uri]?.remove(id) != nil else { return }
        if resourceWatchHolders[uri]?.isEmpty == true {
            resourceWatchHolders.removeValue(forKey: uri)
            guard connected, (try? MCPReplyAuthority().adding(connectionFence).commit {}) != nil else { return }
            await stopResourceSubscription(uri: uri)
        }
    }

    private func stopResourceSubscription(uri: String) async {
        if let subscriptionID = modernResourceWatchIDs.removeValue(forKey: uri) {
            if let http = transport as? MCPHTTPTransport { await http.cancelModernResourceSubscription(subscriptionID) }
            if let compatible = transport as? MCPLegacyCompatibleTransport { await compatible.cancelModernResourceSubscription(subscriptionID) }
            if let stdio = transport as? MCPStdioTransport { await stdio.cancelModernResourceSubscription(subscriptionID) }
        } else if mode == .legacy, connected,
                  (try? MCPReplyAuthority().adding(connectionFence).commit {}) != nil {
            _ = try? await call(method: "resources/unsubscribe", params: .object(["uri": .string(uri)]), authority: .init())
        }
    }

    public func readResource(uri: String, authority: MCPReplyAuthority,
                             serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPResourceResult {
        try await ensureConnected()
        let enabled = await interactionsEnabled()
        return try await readResource(uri: uri, handler: enabled ? serverRequestHandler : nil, authority: authority)
    }

    private func readResource(uri: String, handler: MCPServerRequestHandler?, authority: MCPReplyAuthority?) async throws -> MCPResourceResult {
        let value = try await call(method: "resources/read", params: .object(["uri": .string(uri)]), handler: handler, authority: authority)
        guard let items = value.objectValue?["contents"]?.arrayValue else { throw MCPError.malformedMessage("resources/read result") }
        guard items.count <= 1_000, try JSONEncoder().encode(value).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
        return MCPResourceResult(contents: try items.map(Self.resourceContent))
    }

    public func listPrompts(authority: MCPReplyAuthority) async throws -> [MCPPromptDescriptor] {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let effective = authority.adding(connectionFence).adding(fence)
        return try await withTaskCancellationHandler {
            try effective.commit {}; try await ensureConnected()
            if let serverCapabilities, serverCapabilities["prompts"] == nil {
                throw MCPError.capabilityUnavailable("This MCP server does not advertise prompts.")
            }
            var cursor: String?, seen = Set<String>(), result: [MCPPromptDescriptor] = []
            var names = Set<String>()
            for _ in 0..<100 {
                try Task.checkCancellation(); try effective.commit {}
                var params: [String: MCPJSONValue] = [:]
                if let cursor { params["cursor"] = .string(cursor) }
                let value = try await call(method: "prompts/list", params: .object(params), authority: effective)
                try Task.checkCancellation(); try effective.commit {}
                guard let object = value.objectValue, let items = object["prompts"]?.arrayValue else {
                    throw MCPError.malformedMessage("prompts/list result")
                }
                guard items.count <= 1_000 - result.count else { throw MCPError.outputLimitExceeded }
                for item in items {
                    let descriptor = try Self.promptDescriptor(item)
                    guard names.insert(descriptor.name).inserted else { throw MCPError.malformedMessage("Duplicate prompt name") }
                    result.append(descriptor)
                }
                guard try JSONEncoder().encode(result).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
                guard let next = object["nextCursor"] else { return result }
                guard let next = next.stringValue, !next.isEmpty, next.utf8.count <= 8_192, seen.insert(next).inserted else {
                    throw MCPError.malformedMessage("Invalid prompt pagination cursor")
                }
                cursor = next
            }
            throw MCPError.outputLimitExceeded
        } onCancel: { fence.invalidate() }
    }

    public func getPrompt(name: String, arguments: [String: String], authority: MCPReplyAuthority,
                          serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPPromptResult {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let effective = authority.adding(connectionFence).adding(fence)
        return try await withTaskCancellationHandler {
            try effective.commit {}; try await ensureConnected()
            if let serverCapabilities, serverCapabilities["prompts"] == nil {
                throw MCPError.capabilityUnavailable("This MCP server does not advertise prompts.")
            }
            guard !name.isEmpty, name.utf8.count <= 8_192, arguments.count <= 1_000,
                  arguments.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 8_192 }) else {
                throw MCPError.malformedMessage("Invalid prompt name or arguments")
            }
            let values = arguments.mapValues { MCPJSONValue.string($0) }
            let params = MCPJSONValue.object(["name": .string(name), "arguments": .object(values)])
            guard try JSONEncoder().encode(params).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
            let enabled = await interactionsEnabled()
            let value = try await call(method: "prompts/get", params: params,
                                       handler: enabled ? serverRequestHandler : nil, authority: effective)
            try Task.checkCancellation(); try effective.commit {}
            guard let object = value.objectValue, let items = object["messages"]?.arrayValue,
                  object["description"] == nil || object["description"]?.stringValue != nil else {
                throw MCPError.malformedMessage("prompts/get result")
            }
            guard items.count <= 1_000, try JSONEncoder().encode(value).count <= 4 * 1_024 * 1_024 else {
                throw MCPError.outputLimitExceeded
            }
            return MCPPromptResult(description: object["description"]?.stringValue, messages: try items.map(Self.promptMessage))
        } onCancel: { fence.invalidate() }
    }

    public func supportsArgumentCompletion() async -> Bool {
        connected && serverCapabilities?["completions"]?.objectValue != nil
    }

    public func completeArgument(reference: MCPCompletionReference, name: String, value: String,
                                 context: [String: String], authority: MCPReplyAuthority) async throws -> MCPCompletionResult {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let effective = authority.adding(connectionFence).adding(fence)
        return try await withTaskCancellationHandler {
            try effective.commit {}; try Task.checkCancellation(); try await ensureConnected()
            guard serverCapabilities?["completions"]?.objectValue != nil else {
                throw MCPError.capabilityUnavailable("This MCP server does not advertise completions.")
            }
            let referenceObject: [String: MCPJSONValue]
            let referenceValue: String
            switch reference {
            case .prompt(let prompt): referenceValue = prompt; referenceObject = ["type": .string("ref/prompt"), "name": .string(prompt)]
            case .resource(let uri): referenceValue = uri; referenceObject = ["type": .string("ref/resource"), "uri": .string(uri)]
            }
            guard !referenceValue.isEmpty, referenceValue.utf8.count <= 8_192,
                  !name.isEmpty, name.utf8.count <= 8_192, context.count <= 1_000,
                  context.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 8_192 }) else {
                throw MCPError.malformedMessage("Invalid completion reference or arguments")
            }
            let params: MCPJSONValue = .object(["ref": .object(referenceObject),
                "argument": .object(["name": .string(name), "value": .string(value)]),
                "context": .object(["arguments": .object(context.mapValues { .string($0) })])])
            guard try JSONEncoder().encode(params).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
            try Task.checkCancellation(); try effective.commit {}
            let now = ContinuousClock().now
            completionRequestTimes.removeAll { $0.duration(to: now) >= .seconds(1) }
            guard completionRequestTimes.count < 5 else { throw MCPError.rateLimited }
            completionRequestTimes.append(now)
            let result = try await call(method: "completion/complete", params: params, authority: effective)
            try Task.checkCancellation(); try effective.commit {}
            guard let object = result.objectValue,
                  object["resultType"] == nil || object["resultType"] == .string("complete"),
                  let completion = object["completion"]?.objectValue,
                  let items = completion["values"]?.arrayValue, items.count <= 100,
                  items.allSatisfy({ $0.stringValue != nil }),
                  completion["hasMore"] == nil || completion["hasMore"]?.boolValue != nil else {
                throw MCPError.malformedMessage("completion/complete result")
            }
            guard try JSONEncoder().encode(result).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
            let total: Int?
            if let value = completion["total"] {
                guard case .number(let number) = value, number.isFinite, number >= 0,
                      number <= 9_007_199_254_740_991, number.rounded(.towardZero) == number else {
                    throw MCPError.malformedMessage("completion total")
                }
                total = Int(number)
            } else { total = nil }
            return MCPCompletionResult(values: items.compactMap(\.stringValue), total: total,
                                       hasMore: completion["hasMore"]?.boolValue)
        } onCancel: { fence.invalidate() }
    }

    private static func promptDescriptor(_ value: MCPJSONValue) throws -> MCPPromptDescriptor {
        guard let object = value.objectValue, let name = object["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 8_192,
              object["title"] == nil || object["title"]?.stringValue != nil,
              object["description"] == nil || object["description"]?.stringValue != nil,
              object["arguments"] == nil || object["arguments"]?.arrayValue != nil else {
            throw MCPError.malformedMessage("prompt descriptor")
        }
        let values = object["arguments"]?.arrayValue ?? []
        guard values.count <= 1_000 else { throw MCPError.outputLimitExceeded }
        var names = Set<String>()
        let arguments: [MCPPromptArgument] = try values.map { value in
            guard let arg = value.objectValue, let name = arg["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 8_192,
                  names.insert(name).inserted, arg["title"] == nil || arg["title"]?.stringValue != nil,
                  arg["description"] == nil || arg["description"]?.stringValue != nil,
                  arg["required"] == nil || arg["required"]?.boolValue != nil else {
                throw MCPError.malformedMessage("prompt argument")
            }
            return .init(name: name, title: arg["title"]?.stringValue, description: arg["description"]?.stringValue,
                         required: arg["required"]?.boolValue ?? false)
        }
        return .init(name: name, title: object["title"]?.stringValue, description: object["description"]?.stringValue, arguments: arguments)
    }

    private static func promptMessage(_ value: MCPJSONValue) throws -> MCPPromptMessage {
        guard let object = value.objectValue, let role = object["role"]?.stringValue, ["user", "assistant"].contains(role),
              let content = object["content"], let fields = content.objectValue, let type = fields["type"]?.stringValue else {
            throw MCPError.malformedMessage("prompt message")
        }
        switch type {
        case "text":
            guard fields["text"]?.stringValue != nil else { throw MCPError.malformedMessage("prompt text") }
        case "image", "audio":
            guard let data = fields["data"]?.stringValue, Data(base64Encoded: data) != nil,
                  let mime = fields["mimeType"]?.stringValue, !mime.isEmpty else { throw MCPError.malformedMessage("prompt media") }
        case "resource":
            guard let resource = fields["resource"] else { throw MCPError.malformedMessage("prompt resource") }
            _ = try resourceContent(resource)
        case "resource_link":
            guard let name = fields["name"]?.stringValue, !name.isEmpty,
                  let uri = fields["uri"]?.stringValue, !uri.isEmpty else { throw MCPError.malformedMessage("prompt resource link") }
        default: throw MCPError.malformedMessage("Unsupported prompt content")
        }
        return MCPPromptMessage(role: role, content: content)
    }

    public func close() async { connectionFence.invalidate(); toolHeaderFence.invalidate(); toolHeaderMappings = nil; connected = false; await transport.close() }

    public func checkHealth() async throws {
        if let checked = transport as? any MCPTransportHealthChecking { try await checked.checkHealth() }
    }

    public func retirementFence() async -> MCPReplyFence? {
        guard let observer = transport as? any MCPTransportRetirementObserving else { return nil }
        return await observer.retirementFence()
    }

    public func toolCatalogFence() async -> MCPReplyFence? {
        guard connected, toolCatalogMayChange else { return nil }
        return contentChanges.toolCatalogFence()
    }

    private var toolCatalogMayChange: Bool {
        guard let serverCapabilities else { return true }
        guard let tools = serverCapabilities["tools"] else { return false }
        guard let capabilities = tools.objectValue else { return true }
        guard let listChanged = capabilities["listChanged"] else { return false }
        return listChanged.boolValue ?? true
    }

    public func verifyToolCatalog(_ expected: [MCPToolDescriptor], authority: MCPReplyAuthority) async throws {
        try authority.commit {}
        guard toolCatalogMayChange else { return }
        let monitoring: Bool
        if mode == .legacy {
            if let legacy = transport as? any MCPTransportLegacyEventMonitoring {
                monitoring = await legacy.legacyEventStreamAvailable()
            } else { monitoring = transport is MCPStdioTransport }
        } else if let http = transport as? MCPHTTPTransport {
            monitoring = await http.modernListMonitoringAvailable("toolsListChanged")
        } else if let compatible = transport as? MCPLegacyCompatibleTransport {
            monitoring = await compatible.modernListMonitoringAvailable("toolsListChanged")
        } else if let stdio = transport as? MCPStdioTransport {
            monitoring = await stdio.modernListMonitoringAvailable("toolsListChanged")
        } else { monitoring = false }
        try authority.commit {}
        if !monitoring {
            let current = try await listToolsScoped(authority: authority, updateHeaders: false)
            try authority.commit {}
            guard current.count == expected.count, zip(current, expected).allSatisfy({ current, previous in
                current == previous && current.sourceDigest != nil && current.sourceDigest == previous.sourceDigest
            }) else { throw MCPError.toolCatalogChanged }
        }
    }

    public func contentListFence(_ kind: MCPContentListKind) async -> MCPReplyFence { contentChanges.fence(for: kind) }
    public func listMonitoringAvailable(_ kind: MCPContentListKind) async -> Bool? {
        guard connected else { return false }
        let capability = kind == .resources ? "resources" : "prompts"
        let flag = kind == .resources ? "resourcesListChanged" : "promptsListChanged"
        guard serverCapabilities?[capability]?.objectValue?["listChanged"] == .bool(true) else { return false }
        if mode == .legacy {
            if let monitoring = transport as? any MCPTransportLegacyEventMonitoring {
                return await monitoring.legacyEventStreamAvailable()
            }
            return transport is MCPStdioTransport
        }
        if let http = transport as? MCPHTTPTransport { return await http.modernListMonitoringAvailable(flag) }
        if let compatible = transport as? MCPLegacyCompatibleTransport { return await compatible.modernListMonitoringAvailable(flag) }
        if let stdio = transport as? MCPStdioTransport { return await stdio.modernListMonitoringAvailable(flag) }
        return false
    }

    private func ensureConnected() async throws { if !connected { try await connect() } }
    private func interactionsEnabled() async -> Bool {
        if let compatible = transport as? MCPLegacyCompatibleTransport, await compatible.usesOldSSE() { return false }
        return supportsElicitationForm || (mode == .modern && supportsModernStdioForm) || (mode == .legacy && supportsLegacyStdioForm)
    }
    private func call(method: String, params: MCPJSONValue, handler: MCPServerRequestHandler? = nil, authority: MCPReplyAuthority? = nil, cancellationAuthority: MCPReplyAuthority? = nil, parameterHeaders: [String: String] = [:]) async throws -> MCPJSONValue {
        try await ensureConnected()
        let merged: MCPJSONValue
        if mode == .modern { var o = params.objectValue ?? [:]; for (k, v) in modernMeta().objectValue ?? [:] { o[k] = v }; merged = .object(o) } else { merged = params }
        if mode == .modern && (method == "tools/call" || method == "resources/read" || method == "prompts/get") {
            return try await modernInteractiveCall(method: method, params: merged, handler: handler, authority: authority, cancellationAuthority: cancellationAuthority, parameterHeaders: parameterHeaders)
        }
        let timeout: Duration = handler == nil ? .seconds(30) : .seconds(600)
        let outcomeState = method == "tools/call" ? MCPTaskCancellationState { _ in } : nil
        defer { outcomeState?.finish() }
        do {
            if mode == .legacy, supportsElicitationURL, let handler, let authority,
               ["tools/call", "resources/read", "prompts/get"].contains(method) {
                return try await legacyURLRequiredCall(method: method, params: merged, handler: handler, authority: authority,
                    timeout: timeout, parameterHeaders: parameterHeaders, outcomeState: outcomeState)
            }
            return try unwrap(await legacyTrackedRequest(method: method, params: merged, timeout: timeout,
                handler: handler, authority: authority, parameterHeaders: parameterHeaders, outcomeState: outcomeState))
        } catch {
            if outcomeState?.outcomeMayBeUnknown == true && Self.isUncertainTransportLoss(error) {
                throw MCPError.remoteToolTransportOutcomeUnknown
            }
            if outcomeState?.outcomeMayBeUnknown == true &&
                (error is CancellationError || (error as? MCPError) == .cancelled || (error as? MCPError) == .timeout) {
                throw MCPError.remoteTaskOutcomeUnknown
            }
            throw error
        }
    }

    private func legacyTrackedRequest(method: String, params: MCPJSONValue, timeout: Duration,
                                      handler: MCPServerRequestHandler?, authority: MCPReplyAuthority?,
                                      parameterHeaders: [String: String], outcomeState: MCPTaskCancellationState?) async throws -> MCPRPCResponse {
        try Task.checkCancellation()
        try authority?.commit {}
        outcomeState?.markRequestMayHaveStarted()
        let response = try await rawRequest(method: method, params: params, timeout: timeout, handler: handler,
                                            authority: authority, parameterHeaders: parameterHeaders)
        outcomeState?.markRequestResponseReceived()
        return response
    }

    /// A -32042 response explicitly says the original request was not
    /// processed. Retry it at most once, only after every URL was individually
    /// accepted and the host disclosed that the original request will retry.
    private func legacyURLRequiredCall(method: String, params: MCPJSONValue, handler: @escaping MCPServerRequestHandler,
                                       authority: MCPReplyAuthority, timeout: Duration,
                                       parameterHeaders: [String: String], outcomeState: MCPTaskCancellationState?) async throws -> MCPJSONValue {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let retirement = await (transport as? any MCPTransportRetirementObserving)?.retirementFence()
        var effective = authority.adding(connectionFence).adding(fence)
        if let retirement { effective = effective.adding(retirement) }
        let initialAuthority = effective
        let deadline = MCPInteractionDeadline<MCPJSONValue>()
        return try await withTaskCancellationHandler {
          try await deadline.run(seconds: 600) { [self] in
           try await withTaskCancellationHandler {
            let response = try await legacyTrackedRequest(method: method, params: params, timeout: timeout, handler: handler,
                authority: initialAuthority, parameterHeaders: parameterHeaders, outcomeState: outcomeState)
            guard let error = response.error, error.code == -32042 else { return try unwrap(response) }
            guard retirement != nil else { throw MCPError.capabilityUnavailable("The transport cannot safely authorize URL interaction.") }
            guard let items = error.data?.objectValue?["elicitations"]?.arrayValue, !items.isEmpty, items.count <= 16,
                  try JSONEncoder().encode(MCPJSONValue.array(items)).count <= 256 * 1_024 else {
                throw MCPError.malformedMessage("Invalid URL elicitation requirements")
            }
            var seen = Set<String>()
            for item in items {
                let value = try MCPElicitationURL(params: item, requiresElicitationID: true)
                guard let id = value.elicitationID, seen.insert(id).inserted else {
                    throw MCPError.malformedMessage("Duplicate URL elicitation identifier")
                }
            }
            var watches: [MCPURLCompletionWatch?] = []
            defer { for watch in watches { watch?.cancel() } }
            for item in items {
                let value = try MCPElicitationURL(params: item, requiresElicitationID: true)
                guard let id = value.elicitationID else { throw MCPError.malformedMessage("Missing URL elicitation identifier") }
                watches.append(contentChanges.watchURLCompletion(id: id))
            }
            var retryAuthority = initialAuthority
            for (item, watch) in zip(items, watches) {
                try Task.checkCancellation(); try retryAuthority.commit {}
                let interactionFence = MCPReplyFence()
                let request = MCPServerRequest(jsonrpc: "2.0", id: .string(UUID().uuidString),
                    method: "elicitation/create", params: item)
                    .guardedForHandoff(retryAuthority.adding(interactionFence), retriesOriginalRequest: true)
                    .watchingCompletion(watch)
                let reply: MCPServerReply
                do {
                    reply = try await withTaskCancellationHandler {
                        try await handler(request)
                    } onCancel: { interactionFence.invalidate() }
                } catch { interactionFence.invalidate(); throw error }
                interactionFence.invalidate()
                try Task.checkCancellation()
                switch reply.payload {
                case .error(let error): throw MCPError.rpc(code: error.code, message: String(error.message.prefix(2_000)))
                case .result(let value):
                    guard let object = value.objectValue, Self.validURLResponse(object), let action = object["action"]?.stringValue else {
                        throw MCPError.malformedMessage("Invalid URL elicitation response")
                    }
                    guard action == "accept" else { throw MCPError.cancelled }
                }
                retryAuthority = retryAuthority.combining(reply.authority)
            }
            try Task.checkCancellation(); try retryAuthority.commit {}
            return try unwrap(await legacyTrackedRequest(method: method, params: params, timeout: timeout, handler: handler,
                authority: retryAuthority, parameterHeaders: parameterHeaders, outcomeState: outcomeState))
           } onCancel: { fence.invalidate() }
          }
        } onCancel: { fence.invalidate() }
    }
    private func modernInteractiveCall(method: String, params: MCPJSONValue, handler: MCPServerRequestHandler?, authority: MCPReplyAuthority?, cancellationAuthority: MCPReplyAuthority?, parameterHeaders: [String: String]) async throws -> MCPJSONValue {
        let fence = MCPReplyFence()
        defer { fence.invalidate() }
        let retirement = await (transport as? any MCPTransportRetirementObserving)?.retirementFence()
        var scopedAuthority = (authority ?? MCPReplyAuthority()).adding(connectionFence).adding(fence)
        if let retirement { scopedAuthority = scopedAuthority.adding(retirement) }
        let sendAuthority: MCPReplyAuthority? = authority != nil || handler != nil || transport is any MCPGuardedTransport ? scopedAuthority : nil
        let taskEnabled = method == "tools/call" && retirement != nil && transport is any MCPGuardedTransport &&
            serverCapabilities?["extensions"]?.objectValue?["io.modelcontextprotocol/tasks"]?.objectValue != nil
        var taskParams = params
        var remoteAuthority = (cancellationAuthority ?? authority ?? MCPReplyAuthority()).adding(connectionFence)
        if let retirement { remoteAuthority = remoteAuthority.adding(retirement) }
        let taskMeta = modernMeta(includeTasks: true)
        if taskEnabled, var object = params.objectValue {
            object["_meta"] = taskMeta.objectValue?["_meta"]
            taskParams = .object(object)
        }
        let effectiveParams = taskParams
        let cancelAuthority = remoteAuthority
        let taskState = MCPTaskCancellationState { [self] id in
            let deadline = MCPInteractionDeadline<Void>()
            let cancellationFence = MCPReplyFence()
            defer { cancellationFence.invalidate() }
            _ = try? await deadline.run(seconds: 2) {
                await self.cancelRemoteTask(id: id, meta: taskMeta, authority: cancelAuthority.adding(cancellationFence))
            }
        }
        defer { taskState.finish() }
        let deadline = MCPInteractionDeadline<MCPJSONValue>()
        do {
            return try await withTaskCancellationHandler {
                try await deadline.run(seconds: handler == nil && !taskEnabled ? 30 : 600) { [self] in
                    try await withTaskCancellationHandler {
                        try await driveModernInteractiveCall(method: method, params: effectiveParams, handler: handler, authority: sendAuthority,
                            canGuardHandoff: retirement != nil, parameterHeaders: parameterHeaders,
                            taskEnabled: taskEnabled, taskMeta: taskMeta, taskState: taskState)
                    } onCancel: { fence.invalidate(); taskState.cancel() }
                }
            } onCancel: { fence.invalidate(); taskState.cancel() }
        } catch {
            if taskState.outcomeMayBeUnknown && Self.isUncertainTransportLoss(error) {
                throw MCPError.remoteToolTransportOutcomeUnknown
            }
            if taskState.outcomeMayBeUnknown && (error is CancellationError || (error as? MCPError) == .cancelled || (error as? MCPError) == .timeout) {
                // Give a guarded cancellation its bounded handoff before the
                // service retires the connection in response to this error.
                taskState.cancel()
                if let cancellation = taskState.cancellationTask() { await cancellation.value }
                throw MCPError.remoteTaskOutcomeUnknown
            }
            throw error
        }
    }

    /// These failures do not provide a final tool response. Restrict this to
    /// transport loss; explicit RPC errors and security/validation failures
    /// retain their own meaning and must not be inferred from remote text.
    private nonisolated static func isUncertainTransportLoss(_ error: any Error) -> Bool {
        if let mcp = error as? MCPError, case .processExited = mcp { return true }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return false }
        return [URLError.networkConnectionLost.rawValue, URLError.notConnectedToInternet.rawValue,
                URLError.cannotConnectToHost.rawValue, URLError.timedOut.rawValue].contains(value.code)
    }

    private func driveModernInteractiveCall(method: String, params: MCPJSONValue, handler: MCPServerRequestHandler?,
                                     authority: MCPReplyAuthority?, canGuardHandoff: Bool,
                                     parameterHeaders: [String: String], taskEnabled: Bool,
                                     taskMeta: MCPJSONValue, taskState: MCPTaskCancellationState) async throws -> MCPJSONValue {
        guard let initial = params.objectValue else { throw MCPError.malformedMessage("\(method) parameters") }
        var outgoing = initial
        var sendAuthority = authority
        for round in 0...10 {
            try Task.checkCancellation()
            // Reject an already revoked retry before recording a possible
            // handoff; the transport rechecks atomically at actual I/O.
            try sendAuthority?.commit {}
            // A regular tools/call can also have side effects before its reply
            // arrives. The task extension is optional, not a prerequisite for
            // warning that a handed-off tool's outcome may be unknown.
            if method == "tools/call" { taskState.markRequestMayHaveStarted() }
            let response = try await rawRequest(method: method, params: .object(outgoing),
                timeout: handler == nil ? .seconds(30) : .seconds(600), authority: sendAuthority, parameterHeaders: parameterHeaders)
            if method == "tools/call" && !taskEnabled { taskState.markRequestResponseReceived() }
            let value = try unwrap(response)
            guard let object = value.objectValue else { throw MCPError.malformedMessage("\(method) result") }
            let resultType = object["resultType"]?.stringValue
            if object["resultType"] == nil || resultType == "complete" { return value }
            if resultType == "task" {
                guard taskEnabled, method == "tools/call", let authority else {
                    if method == "tools/call" { throw MCPError.remoteTaskProtocolOutcomeUnknown }
                    throw MCPError.unavailable("The MCP server returned an unexpected task. Its remote outcome may be unknown; check before retrying.")
                }
                let initial: MCPTaskSnapshot
                do { initial = try MCPTaskSnapshot(value, isCreation: true) }
                catch { throw MCPError.remoteTaskProtocolOutcomeUnknown }
                taskState.register(initial.id)
                switch initial.state {
                case .completed(let result):
                    try Task.checkCancellation()
                    try authority.commit {}
                    taskState.finish()
                    return result
                case .failed(let code, let message):
                    taskState.finish()
                    throw MCPError.rpc(code: code, message: message)
                case .cancelled:
                    taskState.finish()
                    throw MCPError.cancelled
                case .working, .inputRequired: break
                }
                do {
                    return try await driveTask(initial, meta: taskMeta, handler: handler, authority: authority,
                                               canGuardHandoff: canGuardHandoff, taskState: taskState)
                } catch {
                    let outstanding = taskState.isOutstanding
                    taskState.cancel()
                    if let cancellation = taskState.cancellationTask() { await cancellation.value }
                    if outstanding && Self.isUncertainTransportLoss(error) {
                        throw MCPError.remoteToolTransportOutcomeUnknown
                    }
                    if outstanding && !(error is CancellationError) && (error as? MCPError) != .cancelled && (error as? MCPError) != .timeout {
                        throw MCPError.remoteTaskProtocolOutcomeUnknown
                    }
                    throw error
                }
            }
            guard resultType == "input_required", round < 10 else {
                throw MCPError.malformedMessage("Unsupported or excessive \(method) result")
            }
            guard object["inputRequests"] != nil || object["requestState"] != nil else {
                throw MCPError.malformedMessage("Missing input requests and request state")
            }
            guard authority != nil else { throw MCPError.capabilityUnavailable("Transport cannot safely resume an interactive request.") }
            if let state = object["requestState"] {
                guard state.stringValue != nil else { throw MCPError.malformedMessage("Invalid request state") }
                outgoing["requestState"] = state
            } else { outgoing.removeValue(forKey: "requestState") }
            outgoing.removeValue(forKey: "inputResponses")
            var retryAuthority = authority
            if let requests = object["inputRequests"] {
                guard let entries = requests.objectValue, entries.count <= 16 else { throw MCPError.malformedMessage("Invalid input requests") }
                if !entries.isEmpty, handler == nil { throw MCPError.capabilityUnavailable("This request requires interactive input.") }
                let orderedRequests: [(String, [String: MCPJSONValue])] = try entries.keys.sorted().map { key in
                    guard let request = entries[key]?.objectValue, request["method"]?.stringValue == "elicitation/create",
                          let requestParams = request["params"]?.objectValue else {
                        throw MCPError.capabilityUnavailable("Unsupported interactive input request.")
                    }
                    if requestParams["mode"] == .string("url") {
                        guard supportsElicitationURL else { throw MCPError.capabilityUnavailable("URL elicitation is not enabled.") }
                        _ = try MCPElicitationURL(params: .object(requestParams), requiresElicitationID: false)
                    } else if requestParams["mode"] != nil && requestParams["mode"] != .string("form") {
                        throw MCPError.capabilityUnavailable("Unsupported interactive input request.")
                    }
                    return (key, requestParams)
                }
                var responses: [String: MCPJSONValue] = [:]
                for (key, requestParams) in orderedRequests {
                    guard let handler else { throw MCPError.capabilityUnavailable("This request requires interactive input.") }
                    try Task.checkCancellation()
                    try retryAuthority?.commit {}
                    let interactionFence = MCPReplyFence()
                    defer { interactionFence.invalidate() }
                    let handoff = (retryAuthority ?? MCPReplyAuthority()).adding(interactionFence)
                    let rawIncoming = MCPServerRequest(jsonrpc: "2.0", id: .string(key), method: "elicitation/create", params: .object(requestParams))
                    let incoming = canGuardHandoff ? rawIncoming.guardedForHandoff(handoff) : rawIncoming
                    let reply = try await withTaskCancellationHandler {
                        try await handler(incoming)
                    } onCancel: { interactionFence.invalidate() }
                    interactionFence.invalidate()
                    try Task.checkCancellation()
                    switch reply.payload {
                    case .error(let error): throw MCPError.rpc(code: error.code, message: String(error.message.prefix(2_000)))
                    case .result(let result):
                        let urlMode = requestParams["mode"] == .string("url")
                        guard let response = result.objectValue, let action = response["action"]?.stringValue,
                              ["accept", "decline", "cancel"].contains(action),
                              urlMode ? Self.validURLResponse(response) : (action != "accept" || response["content"]?.objectValue != nil) else {
                            throw MCPError.malformedMessage("Invalid elicitation response")
                        }
                        responses[key] = result
                    }
                    retryAuthority = (retryAuthority ?? MCPReplyAuthority()).combining(reply.authority)
                }
                outgoing["inputResponses"] = .object(responses)
            } else {
                try await Task.sleep(for: .milliseconds(250))
            }
            guard try JSONEncoder().encode(MCPJSONValue.object(outgoing)).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
            // The next request sends all answers, so every answer's authority must still be valid at its I/O boundary.
            sendAuthority = retryAuthority
        }
        throw MCPError.outputLimitExceeded
    }

    private func driveTask(_ initial: MCPTaskSnapshot, meta: MCPJSONValue, handler: MCPServerRequestHandler?,
                           authority: MCPReplyAuthority, canGuardHandoff: Bool,
                           taskState: MCPTaskCancellationState) async throws -> MCPJSONValue {
        let id = initial.id
        var interval = initial.pollMilliseconds
        var answered: [String: MCPJSONValue] = [:]
        var currentAuthority = authority
        guard let metadata = meta.objectValue?["_meta"] else { throw MCPError.malformedMessage("Missing task metadata") }
        while true {
            try Task.checkCancellation()
            try currentAuthority.commit {}
            try await waitForTaskPoll(interval, authority: currentAuthority)
            try Task.checkCancellation()
            let params: MCPJSONValue = .object(["taskId": .string(id), "_meta": metadata])
            let response = try await rawRequest(method: "tasks/get", params: params, timeout: .seconds(30), authority: currentAuthority)
            let snapshot = try MCPTaskSnapshot(unwrapTask(response, id: id), expectedID: id)
            interval = snapshot.pollMilliseconds
            switch snapshot.state {
            case .working: continue
            case .cancelled:
                taskState.finish()
                throw MCPError.cancelled
            case .failed(let code, let message):
                taskState.finish()
                throw MCPError.rpc(code: code, message: message)
            case .completed(let result):
                try Task.checkCancellation()
                try currentAuthority.commit {}
                taskState.finish()
                return result
            case .inputRequired(let requests):
                guard try JSONEncoder().encode(MCPJSONValue.object(requests)).count <= 256 * 1_024 else { throw MCPError.outputLimitExceeded }
                var outstanding: [String: MCPJSONValue] = [:]
                for key in requests.keys.sorted() {
                    guard !key.isEmpty, key.utf8.count <= 1_024, let value = requests[key] else {
                        throw MCPError.malformedMessage("Invalid task input identifier")
                    }
                    if let previous = answered[key] {
                        guard previous == value else { throw MCPError.malformedMessage("Task reused an input identifier") }
                    } else { outstanding[key] = value }
                }
                guard answered.count + outstanding.count <= 128 else { throw MCPError.outputLimitExceeded }
                if outstanding.isEmpty { continue }
                guard let handler else { throw MCPError.capabilityUnavailable("This task requires interactive input.") }
                var responses: [String: MCPJSONValue] = [:]
                for key in outstanding.keys.sorted() {
                    guard let request = outstanding[key]?.objectValue, request["method"]?.stringValue == "elicitation/create",
                          let requestParams = request["params"]?.objectValue else {
                        throw MCPError.capabilityUnavailable("Unsupported task input request.")
                    }
                    if requestParams["mode"] == .string("url") {
                        guard supportsElicitationURL, canGuardHandoff else { throw MCPError.capabilityUnavailable("URL elicitation is not enabled.") }
                        _ = try MCPElicitationURL(params: .object(requestParams), requiresElicitationID: false)
                    } else if requestParams["mode"] != nil && requestParams["mode"] != .string("form") {
                        throw MCPError.capabilityUnavailable("Unsupported task input request.")
                    }
                    try Task.checkCancellation()
                    try currentAuthority.commit {}
                    let interactionFence = MCPReplyFence()
                    let incoming = MCPServerRequest(jsonrpc: "2.0", id: .string(key), method: "elicitation/create", params: .object(requestParams))
                        .guardedForHandoff(currentAuthority.adding(interactionFence))
                    let reply: MCPServerReply
                    let interactionDeadline = MCPInteractionDeadline<MCPServerReply>()
                    let watchedAuthority = currentAuthority
                    let watcher = Task {
                        await watchedAuthority.waitForInvalidation()
                        guard !Task.isCancelled else { return }
                        interactionFence.invalidate()
                        interactionDeadline.cancel()
                    }
                    do {
                        reply = try await withTaskCancellationHandler {
                            try await interactionDeadline.run(seconds: 600) { try await handler(incoming) }
                        }
                            onCancel: { interactionFence.invalidate() }
                    } catch { watcher.cancel(); interactionFence.invalidate(); throw error }
                    watcher.cancel()
                    interactionFence.invalidate()
                    try Task.checkCancellation()
                    switch reply.payload {
                    case .error(let error): throw MCPError.rpc(code: error.code, message: String(error.message.replacingOccurrences(of: id, with: "[task]").prefix(2_000)))
                    case .result(let value):
                        let urlMode = requestParams["mode"] == .string("url")
                        guard let object = value.objectValue, let action = object["action"]?.stringValue,
                              ["accept", "decline", "cancel"].contains(action),
                              urlMode ? Self.validURLResponse(object) : (action != "accept" || object["content"]?.objectValue != nil) else {
                            throw MCPError.malformedMessage("Invalid task elicitation response")
                        }
                        responses[key] = value
                    }
                    currentAuthority = currentAuthority.combining(reply.authority)
                }
                let update: MCPJSONValue = .object(["taskId": .string(id), "_meta": metadata, "inputResponses": .object(responses)])
                guard try JSONEncoder().encode(update).count <= 4 * 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
                let acknowledgement = try unwrapTask(await rawRequest(method: "tasks/update", params: update, timeout: .seconds(30), authority: currentAuthority), id: id)
                guard let ack = acknowledgement.objectValue, ack["resultType"] == nil || ack["resultType"] == .string("complete") else {
                    throw MCPError.malformedMessage("Invalid task update acknowledgement")
                }
                for (key, value) in outstanding { answered[key] = value }
            }
        }
    }

    private nonisolated func waitForTaskPoll(_ milliseconds: Int64, authority: MCPReplyAuthority) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await Task.sleep(for: .milliseconds(milliseconds)) }
            group.addTask {
                await authority.waitForInvalidation()
                try Task.checkCancellation()
                throw MCPError.cancelled
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        try authority.commit {}
    }

    private func cancelRemoteTask(id: String, meta: MCPJSONValue, authority: MCPReplyAuthority) async {
        guard let metadata = meta.objectValue?["_meta"] else { return }
        let params: MCPJSONValue = .object(["taskId": .string(id), "_meta": metadata])
        do {
            try authority.commit {}
            let response = try await rawRequest(method: "tasks/cancel", params: params, timeout: .seconds(2), authority: authority)
            _ = try unwrapTask(response, id: id)
        } catch { /* Cancellation is cooperative; the remote outcome may remain unknown. */ }
    }

    private nonisolated func unwrapTask(_ response: MCPRPCResponse, id: String) throws -> MCPJSONValue {
        if let error = response.error {
            throw MCPError.rpc(code: error.code, message: String(error.message.replacingOccurrences(of: id, with: "[task]").prefix(2_000)))
        }
        guard let value = response.result else { throw MCPError.malformedMessage("Missing task response") }
        return value
    }

    private func rawRequest(method: String, params: MCPJSONValue?, timeout: Duration,
                            handler: MCPServerRequestHandler? = nil, authority: MCPReplyAuthority? = nil, parameterHeaders: [String: String] = [:]) async throws -> MCPRPCResponse {
        let id = nextID; nextID += 1
        let rpc = MCPRPCRequest(id: id, method: method, params: params).withParameterHeaders(parameterHeaders)
        let canReceiveLegacyStdioRequests = mode == .legacy && supportsLegacyStdioForm
        let oldSSE = await (transport as? MCPLegacyCompatibleTransport)?.usesOldSSE() ?? false
        let baseHandler: MCPServerRequestHandler? = oldSSE ? nil : (handler ?? ((supportsElicitationForm || canReceiveLegacyStdioRequests) ? Self.cancelUnscopedRequest : nil))
        let allowURL = supportsElicitationURL && mode == .legacy
        let changes = contentChanges
        let effectiveHandler: MCPServerRequestHandler?
        if let downstream = baseHandler {
            effectiveHandler = { @Sendable (request: MCPServerRequest) async throws -> MCPServerReply in
                if request.method == "elicitation/create", request.params?.objectValue?["mode"] == .string("url") {
                    guard allowURL, let url = try? MCPElicitationURL(params: request.params, requiresElicitationID: true),
                          let id = url.elicitationID else {
                        return .error(.init(code: -32602, message: "Unsupported or invalid URL elicitation."))
                    }
                    let watch = changes.watchURLCompletion(id: id)
                    defer { watch?.cancel() }
                    let reply = try await downstream(request.watchingCompletion(watch))
                    if case .result(let value) = reply.payload {
                        guard let object = value.objectValue, Self.validURLResponse(object) else {
                            throw MCPError.malformedMessage("Invalid URL elicitation response")
                        }
                    }
                    return reply
                }
                return try await downstream(request)
            }
        } else { effectiveHandler = nil }
        if let authority {
            guard let guarded = transport as? any MCPGuardedTransport else {
                throw MCPError.capabilityUnavailable("Transport cannot safely start an authorized tool call.")
            }
            return try await guarded.request(rpc, timeout: timeout,
                                             authority: authority, serverRequestHandler: effectiveHandler)
        }
        if let handler = effectiveHandler {
            guard let interactive = transport as? any MCPInteractiveTransport else {
                throw MCPError.capabilityUnavailable("Transport cannot handle server requests.")
            }
            return try await interactive.request(rpc, timeout: timeout, serverRequestHandler: handler)
        }
        return try await transport.request(rpc, timeout: timeout)
    }
    private static let cancelUnscopedRequest: MCPServerRequestHandler = { request in
        guard request.method == "elicitation/create" else {
            return .error(.init(code: -32601, message: "Unsupported server request."))
        }
        if let mode = request.params?.objectValue?["mode"], mode != .string("form") && mode != .string("url") {
            return .error(.init(code: -32602, message: "Unsupported elicitation mode."))
        }
        return .result(.object(["action": .string("cancel")]))
    }
    private static func validURLResponse(_ object: [String: MCPJSONValue]) -> Bool {
        guard Set(object.keys).isSubset(of: ["action", "_meta"]),
              let action = object["action"]?.stringValue, ["accept", "decline", "cancel"].contains(action) else { return false }
        return object["_meta"] == nil || object["_meta"]?.objectValue != nil
    }
    private nonisolated func unwrap(_ response: MCPRPCResponse) throws -> MCPJSONValue {
        if let error = response.error {
            if error.code == -32021,
               error.data?.objectValue?["requiredCapabilities"]?.objectValue?["extensions"]?.objectValue?["io.modelcontextprotocol/tasks"] != nil {
                throw MCPError.rpc(code: error.code, message: "This MCP tool requires task support that could not be enabled safely for this connection.")
            }
            throw MCPError.rpc(code: error.code, message: String(error.message.prefix(2_000)))
        }
        guard let result = response.result else { throw MCPError.malformedMessage("missing result") }
        return result
    }
    private func modernMeta(includeTasks: Bool = false) -> MCPJSONValue { .object(["_meta": .object([
        "io.modelcontextprotocol/protocolVersion": .string(MCPProtocol.current),
        "io.modelcontextprotocol/clientInfo": .object(["name": .string("Filicon"), "version": .string("1")]),
        "io.modelcontextprotocol/clientCapabilities": modernClientCapabilities(includeTasks: includeTasks)
    ])]) }
    private func modernClientCapabilities(includeTasks: Bool = false) -> MCPJSONValue {
        var capabilities: [String: MCPJSONValue] = [:]
        if supportsModernStdioForm || supportsElicitationForm {
            var modes: [String: MCPJSONValue] = ["form": .object([:])]
            if supportsElicitationURL { modes["url"] = .object([:]) }
            capabilities["elicitation"] = .object(modes)
        }
        if includeTasks { capabilities["extensions"] = .object(["io.modelcontextprotocol/tasks": .object([:])]) }
        return .object(capabilities)
    }
    private func clientCapabilities() -> MCPJSONValue {
        guard supportsElicitationForm || supportsLegacyStdioForm else { return .object([:]) }
        var modes: [String: MCPJSONValue] = ["form": .object([:])]
        if supportsElicitationURL { modes["url"] = .object([:]) }
        return .object(["elicitation": .object(modes)])
    }
    private static func content(_ value: MCPJSONValue) throws -> MCPContent {
        guard let o = value.objectValue, let type = o["type"]?.stringValue else { throw MCPError.malformedMessage("content") }
        return MCPContent(type: type, text: o["text"]?.stringValue.map { String($0.prefix(1_000_000)) }, data: o["blob"]?.stringValue ?? o["data"]?.stringValue, mimeType: o["mimeType"]?.stringValue, uri: o["uri"]?.stringValue)
    }
    private static func resourceContent(_ value: MCPJSONValue) throws -> MCPContent {
        guard let object = value.objectValue, let uri = object["uri"]?.stringValue, !uri.isEmpty,
              object["mimeType"] == nil || object["mimeType"]?.stringValue != nil else {
            throw MCPError.malformedMessage("resource content")
        }
        let mimeType = object["mimeType"]?.stringValue
        if let text = object["text"]?.stringValue, object["blob"] == nil {
            return MCPContent(type: "text", text: text, mimeType: mimeType, uri: uri)
        }
        if let blob = object["blob"]?.stringValue, object["text"] == nil, Data(base64Encoded: blob) != nil {
            return MCPContent(type: "blob", data: blob, mimeType: mimeType, uri: uri)
        }
        throw MCPError.malformedMessage("resource content")
    }
}
