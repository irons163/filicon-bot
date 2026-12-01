import Foundation

public protocol MCPConnectionFactory: Sendable {
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection
}

public struct DefaultMCPConnectionFactory: MCPConnectionFactory {
    private let resolver: MCPSecretResolver
    private let authorizationResolver: MCPAuthorizationResolver?
    private let refresher: MCPAuthorizationRefresher?

    public init(secretResolver: @escaping MCPSecretResolver) {
        resolver = secretResolver
        authorizationResolver = nil
        refresher = nil
    }

    public init(secretResolver: @escaping MCPSecretResolver, authorizationResolver: @escaping MCPAuthorizationResolver,
                authorizationRefresher: @escaping MCPAuthorizationRefresher) {
        resolver = secretResolver
        self.authorizationResolver = authorizationResolver
        refresher = authorizationRefresher
    }

    public func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport: any MCPTransport
        var supportsForm = false
        switch config.transport {
        case .stdio(let executable, let arguments, let references, let workingDirectory):
            transport = MCPStdioTransport(
                executable: executable,
                arguments: arguments,
                environmentReferences: references,
                workingDirectory: workingDirectory,
                secretResolver: resolver
            )
        case .streamableHTTP(let url, let references):
            supportsForm = true
            transport = try MCPHTTPTransport(
                endpoint: url,
                headerReferences: references,
                secretResolver: resolver,
                authorizationResolver: authorizationResolver,
                authorizationRefresher: refresher
            )
        case .legacySSE(let url, let references):
            supportsForm = true
            transport = try MCPLegacyCompatibleTransport(endpoint: url, headerReferences: references,
                resolver: resolver, authorizationResolver: authorizationResolver, authorizationRefresher: refresher,
                loader: MCPSecureURLSessionLoader(allowRedirects: references.isEmpty))
        }
        let stdioForm: Bool
        if case .stdio = config.transport { stdioForm = true } else { stdioForm = false }
        return MCPClient(serverIdentifier: config.identifier, transport: transport, supportsElicitationForm: supportsForm,
                         supportsModernStdioForm: stdioForm, supportsLegacyStdioForm: stdioForm,
                         supportsElicitationURL: supportsForm || stdioForm)
    }
}

public struct MCPBackgroundCatalogEvent: Sendable {
    public let snapshot: MCPCatalogSnapshot
    public let retiredServerIdentifier: String?
    public let retiredConfigurationVersion: UInt64?
}

public struct MCPBrowserContentLease: Sendable {
    public let authority: MCPReplyAuthority
    public let listFence: MCPReplyFence?
    public let listMonitoringAvailable: Bool?
}

public actor MCPService {
    private struct Lease: Sendable {
        let id: UUID
        let generation: UInt64
        let replyFence: MCPReplyFence
        let toolCatalogFence: MCPReplyFence?
        let establishedAt: ContinuousClock.Instant
        var connection: any MCPConnection
        var tools: [MCPToolDescriptor]
        var discoveredTools: [MCPToolDescriptor]
    }

    private struct InFlight {
        let id: UUID
        let generation: UInt64
        let task: Task<Lease, any Error>
    }

    private let factory: any MCPConnectionFactory
    private let onBackgroundCatalogChange: @Sendable (MCPBackgroundCatalogEvent) -> Void
    private var configs: [String: MCPServerConfig] = [:]
    private var leases: [String: Lease] = [:]
    private var statuses: [String: MCPServerStatus] = [:]
    private var revision: UInt64 = 0
    private var nextGeneration: UInt64 = 0
    private var generations: [String: UInt64] = [:]
    private var nextConfigurationVersion: UInt64 = 0
    private var configurationVersions: [String: UInt64] = [:]
    private var inFlight: [String: InFlight] = [:]
    private var retirementWatchers: [String: Task<Void, Never>] = [:]
    private var toolCatalogWatchers: [String: Task<Void, Never>] = [:]
    private var reconnectTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var closingRetired: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var rapidRetirements: [String: Int] = [:]

    public init(factory: any MCPConnectionFactory, onBackgroundCatalogChange: @escaping @Sendable (MCPBackgroundCatalogEvent) -> Void = { _ in }) {
        self.factory = factory
        self.onBackgroundCatalogChange = onBackgroundCatalogChange
    }

    deinit {
        for task in retirementWatchers.values { task.cancel() }
        for task in toolCatalogWatchers.values { task.cancel() }
        for entry in reconnectTasks.values { entry.task.cancel() }
    }

    public func replaceConfigs(_ values: [MCPServerConfig]) async throws {
        #if FILICON_LIMITED_BETA
        guard values.isEmpty else { throw MCPError.capabilityUnavailable("MCP is disabled in the limited beta.") }
        #endif
        try MCPServerConfig.validateUnique(values)
        let next = Dictionary(uniqueKeysWithValues: values.map { ($0.identifier, $0) })
        let changed = Set(configs.keys).union(next.keys).filter { configs[$0] != next[$0] }
        configs = next
        var closing: [any MCPConnection] = []
        for identifier in changed {
            rapidRetirements.removeValue(forKey: identifier)
            nextConfigurationVersion &+= 1
            configurationVersions[identifier] = nextConfigurationVersion
            if let connection = invalidate(identifier: identifier) { closing.append(connection) }
            if let config = next[identifier] { statuses[identifier] = config.enabled ? .connecting : .disabled }
            else { statuses.removeValue(forKey: identifier) }
        }
        revision &+= 1
        for connection in closing { await connection.close() }
    }

    public func configsSnapshot() -> [MCPServerConfig] {
        configs.values.sorted { $0.identifier < $1.identifier }
    }

    public func isCurrentCatalogRevision(_ value: UInt64) -> Bool { revision == value }

    public func refresh() async {
        let identifiers = configs.keys.sorted()
        for identifier in identifiers {
            guard configs[identifier]?.enabled == true else {
                statuses[identifier] = .disabled
                continue
            }
            do { _ = try await connectAndDiscover(identifier: identifier, force: true) }
            catch { /* The current connection attempt records its own failure. */ }
        }
        revision &+= 1
    }

    public func catalog() async -> MCPCatalogSnapshot {
        // A background transport notification may retire the connection while
        // no tool call is running. Never keep publishing its old catalog.
        for identifier in configs.keys.sorted() {
            guard let lease = leases[identifier], let checked = lease.connection as? any MCPConnectionHealthChecking else { continue }
            do { try await checked.checkHealth() }
            catch {
                if Task.isCancelled { break }
                if isCurrent(lease, identifier: identifier) {
                    let connection = invalidate(identifier: identifier)
                    if let connection { await connection.close() }
                }
            }
        }
        for identifier in configs.keys.sorted() where configs[identifier]?.enabled == true && leases[identifier] == nil {
            do { _ = try await connectAndDiscover(identifier: identifier, force: false) }
            catch { /* Superseded attempts must not restore stale status. */ }
        }
        return currentCatalogSnapshot()
    }

    private func currentCatalogSnapshot() -> MCPCatalogSnapshot {
        let tools = leases.values.filter { lease in
            guard let fence = lease.toolCatalogFence else { return true }
            return (try? MCPReplyAuthority().adding(fence).commit {}) != nil
        }.flatMap(\.tools).sorted {
            $0.serverIdentifier == $1.serverIdentifier
                ? $0.name < $1.name
                : $0.serverIdentifier < $1.serverIdentifier
        }
        let versions = configurationVersions.filter { configs[$0.key] != nil }
        return MCPCatalogSnapshot(revision: revision, tools: tools, statuses: statuses, configurationVersions: versions)
    }

    public func callTool(server identifier: String, name: String, arguments: MCPJSONValue,
                         expectedConfigurationVersion: UInt64? = nil,
                         authority: MCPReplyAuthority? = nil) async throws -> MCPToolResult {
        try await callTool(server: identifier, name: name, arguments: arguments,
                           expectedConfigurationVersion: expectedConfigurationVersion, authority: authority, handler: nil)
    }

    public func callTool(server identifier: String, name: String, arguments: MCPJSONValue,
                         expectedConfigurationVersion: UInt64? = nil,
                         authority: MCPReplyAuthority? = nil,
                         serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPToolResult {
        try await callTool(server: identifier, name: name, arguments: arguments,
                           expectedConfigurationVersion: expectedConfigurationVersion, authority: authority, handler: serverRequestHandler)
    }

    private func callTool(server identifier: String, name: String, arguments: MCPJSONValue,
                          expectedConfigurationVersion: UInt64?,
                          authority: MCPReplyAuthority?,
                          handler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let requiresGuardedConnection = authority != nil
        let guardedAuthority = (authority ?? MCPReplyAuthority()).adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await performToolCall(server: identifier, name: name, arguments: arguments,
                expectedConfigurationVersion: expectedConfigurationVersion, authority: guardedAuthority,
                cancellationAuthority: authority ?? MCPReplyAuthority(),
                requiresGuardedConnection: requiresGuardedConnection, handler: handler)
        } onCancel: { cancellationFence.invalidate() }
    }

    private func performToolCall(server identifier: String, name: String, arguments: MCPJSONValue,
                                 expectedConfigurationVersion: UInt64?, authority: MCPReplyAuthority, cancellationAuthority: MCPReplyAuthority,
                                 requiresGuardedConnection: Bool,
                                 handler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        // A revoked caller must not start connection discovery or disturb an existing transport.
        try authority.commit {}
        guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
        guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
        try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
        let lease = try await connectAndDiscover(identifier: identifier, force: false)
        try requireCurrent(lease, identifier: identifier)
        try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
        guard configs[identifier] == config else { throw MCPError.cancelled }
        guard lease.tools.contains(where: { $0.name == name }) else { throw MCPError.unknownTool(name) }
        if config.disabledTools.contains(name) || config.enabledTools.map({ !$0.contains(name) }) == true {
            throw MCPError.toolDisabled(name)
        }
        let result: MCPToolResult
        do {
            let catalogAuthority = lease.toolCatalogFence.map { authority.adding(lease.replyFence).adding($0) }
                ?? authority.adding(lease.replyFence)
            try catalogAuthority.commit {}
            if let guarding = lease.connection as? any MCPConnectionToolCatalogGuarding {
                try await guarding.verifyToolCatalog(lease.discoveredTools, authority: catalogAuthority)
                try requireCurrent(lease, identifier: identifier)
                try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
                try catalogAuthority.commit {}
            }
            let guardedHandler: MCPServerRequestHandler?
            if let handler {
                guardedHandler = { incoming in
                    try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                    let reply = try await handler(incoming)
                    try Task.checkCancellation()
                    try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                    var guarded = reply.guarded(by: lease.replyFence)
                    if let fence = lease.toolCatalogFence { guarded = guarded.guarded(by: fence) }
                    return guarded
                }
            } else { guardedHandler = nil }
            if let guarded = lease.connection as? any MCPTaskCancellationConnection {
                let cancelAuthority = lease.toolCatalogFence.map { cancellationAuthority.adding(lease.replyFence).adding($0) }
                    ?? cancellationAuthority.adding(lease.replyFence)
                result = try await guarded.callTool(name: name, arguments: arguments,
                    authority: catalogAuthority, cancellationAuthority: cancelAuthority, serverRequestHandler: guardedHandler)
            } else if let guarded = lease.connection as? any MCPGuardedConnection {
                result = try await guarded.callTool(name: name, arguments: arguments,
                    authority: catalogAuthority, serverRequestHandler: guardedHandler)
            } else if requiresGuardedConnection || lease.toolCatalogFence != nil {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely start an authorized tool call.")
            } else if let guardedHandler {
                if let connection = lease.connection as? any MCPInteractiveConnection {
                    result = try await connection.callTool(name: name, arguments: arguments, serverRequestHandler: guardedHandler)
                } else { result = try await lease.connection.callTool(name: name, arguments: arguments) }
            } else { result = try await lease.connection.callTool(name: name, arguments: arguments) }
        }
        catch {
            if (error as? MCPError) == .remoteToolTransportOutcomeUnknown || (error as? MCPError) == .remoteTaskProtocolOutcomeUnknown {
                if isCurrent(lease, identifier: identifier), let connection = invalidate(identifier: identifier) {
                    await connection.close()
                }
                throw error
            }
            if (error as? MCPError) == .remoteTaskOutcomeUnknown { throw error }
            guard isCurrent(lease, identifier: identifier) else { throw Self.changedDuringToolCall }
            if (error as? MCPError) == .toolCatalogChanged {
                retireInBackground(lease, identifier: identifier)
                throw error
            }
            if Self.isConnectionFailure(error, transport: config.transport) {
                let connection = invalidate(identifier: identifier)
                if let connection { await connection.close() }
            }
            throw error
        }
        guard isCurrent(lease, identifier: identifier) else { throw Self.changedDuringToolCall }
        return result
    }

    public func requireConfigurationVersion(_ expected: UInt64, serverIdentifier: String) throws {
        guard configs[serverIdentifier]?.enabled == true else {
            throw MCPError.unavailable("MCP settings or tool catalog changed. Refresh and approve it again.")
        }
        try validateConfigurationVersion(expected, identifier: serverIdentifier)
        if let fence = leases[serverIdentifier]?.toolCatalogFence {
            do { try MCPReplyAuthority().adding(fence).commit {} }
            catch { throw MCPError.toolCatalogChanged }
        }
    }

    private func validateConfigurationVersion(_ expected: UInt64?, identifier: String) throws {
        guard expected == nil || configurationVersions[identifier] == expected else {
            throw MCPError.unavailable("MCP settings or tool catalog changed. Refresh and approve it again.")
        }
    }

    private func requireInteractionLease(_ lease: Lease, identifier: String, config: MCPServerConfig) throws {
        try requireCurrent(lease, identifier: identifier)
        guard configs[identifier] == config, !Task.isCancelled else { throw MCPError.cancelled }
    }

    /// Retain both the service lease and the actual transport retirement fence.
    /// A browser must not publish an old result while the actor's retirement
    /// watcher is still waiting to deliver its asynchronous catalog update.
    public func browserContentAuthority(server identifier: String, expectedConfigurationVersion: UInt64,
                                        authority: MCPReplyAuthority) async throws -> MCPReplyAuthority {
        try await browserContentLease(server: identifier, expectedConfigurationVersion: expectedConfigurationVersion,
                                      kind: nil, authority: authority).authority
    }

    public func browserContentLease(server identifier: String, expectedConfigurationVersion: UInt64,
                                    kind: MCPContentListKind?, authority: MCPReplyAuthority) async throws -> MCPBrowserContentLease {
        try authority.commit {}; try Task.checkCancellation()
        guard let config = configs[identifier], config.enabled else { throw MCPError.unknownServer(identifier) }
        try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
        let lease = try await connectAndDiscover(identifier: identifier, force: false)
        try requireCurrent(lease, identifier: identifier)
        try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
        guard configs[identifier] == config else { throw MCPError.cancelled }
        let transportFence = await (lease.connection as? any MCPConnectionRetirementObserving)?.retirementFence()
        var baseline = authority.adding(lease.replyFence)
        if let transportFence { baseline = baseline.adding(transportFence) }
        for _ in 0..<4 {
            try Task.checkCancellation()
            let listFence: MCPReplyFence?
            if let kind, let observer = lease.connection as? any MCPConnectionContentChangeObserving {
                listFence = await observer.contentListFence(kind)
            } else { listFence = nil }
            let listMonitoringAvailable: Bool?
            if let kind, let monitor = lease.connection as? any MCPConnectionListMonitoringStatus {
                listMonitoringAvailable = await monitor.listMonitoringAvailable(kind)
            } else { listMonitoringAvailable = nil }
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            let result = listFence.map { baseline.adding($0) } ?? baseline
            do {
                try result.commit {}
                return .init(authority: result, listFence: listFence, listMonitoringAvailable: listMonitoringAvailable)
            } catch {
                // A list notification or stream boundary can race snapshot
                // capture. Retry only while the original lease still holds.
                try baseline.commit {}
            }
        }
        throw MCPError.cancelled
    }

    public func watchResource(server identifier: String, uri: String, expectedConfigurationVersion: UInt64,
                              authority: MCPReplyAuthority) async throws -> MCPResourceUpdateLease? {
        try authority.commit {}; try Task.checkCancellation()
        guard let config = configs[identifier], config.enabled else { throw MCPError.unknownServer(identifier) }
        try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
        let lease = try await connectAndDiscover(identifier: identifier, force: false)
        try requireCurrent(lease, identifier: identifier)
        guard configs[identifier] == config else { throw MCPError.cancelled }
        guard let connection = lease.connection as? any MCPConnectionResourceUpdateWatching else { return nil }
        let scoped = authority.adding(lease.replyFence)
        let watch = try await connection.watchResource(uri: uri, authority: scoped)
        do {
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            try Task.checkCancellation(); try scoped.commit {}
            return watch
        } catch { watch?.cancel(); throw error }
    }

    public func listResources(server identifier: String) async throws -> [MCPResourceDescriptor] {
        let lease = try await connectAndDiscover(identifier: identifier, force: false)
        try requireCurrent(lease, identifier: identifier)
        do {
            let result = try await lease.connection.listResources()
            try requireCurrent(lease, identifier: identifier)
            return result
        } catch {
            await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
            throw error
        }
    }

    public func listResources(server identifier: String, expectedConfigurationVersion: UInt64,
                              authority: MCPReplyAuthority) async throws -> [MCPResourceDescriptor] {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}
            try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedResourceConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely list resources.")
            }
            do {
                let listAuthority = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.listResources(authority: listAuthority)
                try requireCurrent(lease, identifier: identifier)
                try listAuthority.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    public func listResourceTemplates(server identifier: String, expectedConfigurationVersion: UInt64,
                                      authority: MCPReplyAuthority) async throws -> [MCPResourceTemplateDescriptor] {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}; try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedResourceTemplateConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely list resource templates.")
            }
            do {
                let effective = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.listResourceTemplates(authority: effective)
                try requireCurrent(lease, identifier: identifier); try Task.checkCancellation(); try effective.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    public func readResource(server identifier: String, uri: String) async throws -> MCPResourceResult {
        let lease = try await connectAndDiscover(identifier: identifier, force: false)
        try requireCurrent(lease, identifier: identifier)
        do {
            let result = try await lease.connection.readResource(uri: uri)
            try requireCurrent(lease, identifier: identifier)
            return result
        } catch {
            await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
            throw error
        }
    }

    public func readResource(server identifier: String, uri: String, expectedConfigurationVersion: UInt64? = nil,
                             authority: MCPReplyAuthority,
                             serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPResourceResult {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}
            try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPInteractiveResourceConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely handle interactive resource reads.")
            }
            let guardedHandler: MCPServerRequestHandler = { incoming in
                try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                let reply = try await serverRequestHandler(incoming)
                try Task.checkCancellation()
                try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                return reply.guarded(by: lease.replyFence)
            }
            do {
                let readAuthority = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.readResource(uri: uri, authority: readAuthority,
                                                               serverRequestHandler: guardedHandler)
                try requireCurrent(lease, identifier: identifier)
                try Task.checkCancellation()
                try readAuthority.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    public func listPrompts(server identifier: String, expectedConfigurationVersion: UInt64,
                            authority: MCPReplyAuthority) async throws -> [MCPPromptDescriptor] {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}; try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedPromptConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely list prompts.")
            }
            do {
                let effective = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.listPrompts(authority: effective)
                try requireCurrent(lease, identifier: identifier); try Task.checkCancellation(); try effective.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    public func getPrompt(server identifier: String, name: String, arguments: [String: String],
                          expectedConfigurationVersion: UInt64, authority: MCPReplyAuthority,
                          serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPPromptResult {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}; try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedPromptConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely retrieve prompts.")
            }
            let guardedHandler: MCPServerRequestHandler = { incoming in
                try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                let reply = try await serverRequestHandler(incoming)
                try Task.checkCancellation()
                try await self.requireInteractionLease(lease, identifier: identifier, config: config)
                return reply.guarded(by: lease.replyFence)
            }
            do {
                let effective = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.getPrompt(name: name, arguments: arguments, authority: effective,
                                                            serverRequestHandler: guardedHandler)
                try requireCurrent(lease, identifier: identifier); try Task.checkCancellation(); try effective.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    public func supportsArgumentCompletion(server identifier: String, expectedConfigurationVersion: UInt64,
                                           authority: MCPReplyAuthority) async throws -> Bool {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}; try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedCompletionConnection else { return false }
            let effective = scopedAuthority.adding(lease.replyFence)
            try effective.commit {}
            let result = await connection.supportsArgumentCompletion()
            try requireCurrent(lease, identifier: identifier); try Task.checkCancellation(); try effective.commit {}
            return result
        } onCancel: { cancellationFence.invalidate() }
    }

    public func completeArgument(server identifier: String, reference: MCPCompletionReference, name: String, value: String,
                                 context: [String: String], expectedConfigurationVersion: UInt64,
                                 authority: MCPReplyAuthority) async throws -> MCPCompletionResult {
        let cancellationFence = MCPReplyFence()
        defer { cancellationFence.invalidate() }
        let scopedAuthority = authority.adding(cancellationFence)
        return try await withTaskCancellationHandler {
            try scopedAuthority.commit {}; try Task.checkCancellation()
            guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
            guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            let lease = try await connectAndDiscover(identifier: identifier, force: false)
            try requireCurrent(lease, identifier: identifier)
            try validateConfigurationVersion(expectedConfigurationVersion, identifier: identifier)
            guard configs[identifier] == config else { throw MCPError.cancelled }
            guard let connection = lease.connection as? any MCPGuardedCompletionConnection else {
                throw MCPError.capabilityUnavailable("The configured MCP connection cannot safely request completions.")
            }
            do {
                let effective = scopedAuthority.adding(lease.replyFence)
                let result = try await connection.completeArgument(reference: reference, name: name, value: value,
                                                                   context: context, authority: effective)
                try requireCurrent(lease, identifier: identifier); try Task.checkCancellation(); try effective.commit {}
                return result
            } catch {
                await retireFailedResourceConnection(error, lease: lease, identifier: identifier)
                throw error
            }
        } onCancel: { cancellationFence.invalidate() }
    }

    private func retireFailedResourceConnection(_ error: Error, lease: Lease, identifier: String) async {
        guard isCurrent(lease, identifier: identifier), let config = configs[identifier],
              Self.isConnectionFailure(error, transport: config.transport) else { return }
        let connection = invalidate(identifier: identifier)
        if let connection { await connection.close() }
    }

    public func disconnectAll() async {
        rapidRetirements.removeAll()
        var closing: [any MCPConnection] = []
        for identifier in Set(configs.keys).union(leases.keys).union(inFlight.keys) {
            if let connection = invalidate(identifier: identifier) { closing.append(connection) }
            if let config = configs[identifier] { statuses[identifier] = config.enabled ? .connecting : .disabled }
        }
        revision &+= 1
        for connection in closing { await connection.close() }
    }

    private func connectAndDiscover(identifier: String, force: Bool) async throws -> Lease {
        guard let config = configs[identifier] else { throw MCPError.unknownServer(identifier) }
        guard config.enabled else { throw MCPError.unavailable("MCP server is disabled.") }
        if !force, let lease = leases[identifier] { return lease }
        if force {
            let connection = invalidate(identifier: identifier)
            let expectedGeneration = generations[identifier]
            if let connection { await connection.close() }
            guard generations[identifier] == expectedGeneration, configs[identifier] == config else { throw MCPError.cancelled }
        }
        if let closing = closingRetired[identifier] {
            await closing.task.value
            try Task.checkCancellation()
            guard configs[identifier] == config, configs[identifier]?.enabled == true else { throw MCPError.cancelled }
            if closingRetired[identifier]?.id == closing.id { closingRetired.removeValue(forKey: identifier) }
        }
        if let lease = leases[identifier] { return lease }
        if let existing = inFlight[identifier] {
            let lease = try await existing.task.value
            try requireCurrent(lease, identifier: identifier)
            return lease
        }
        let generation = generations[identifier] ?? 0
        let attempt = UUID()
        statuses[identifier] = .connecting
        let task = Task { try await self.establish(identifier: identifier, config: config, generation: generation, attempt: attempt) }
        inFlight[identifier] = InFlight(id: attempt, generation: generation, task: task)
        let lease = try await task.value
        try requireCurrent(lease, identifier: identifier)
        return lease
    }

    private func establish(identifier: String, config: MCPServerConfig, generation: UInt64, attempt: UUID) async throws -> Lease {
        var connection: (any MCPConnection)?
        do {
            let created = try await factory.connection(for: config)
            connection = created
            try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt)
            try await created.connect()
            try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt)
            var catalogFence: MCPReplyFence?
            var discovered: [MCPToolDescriptor] = []
            var stableCatalog = false
            for _ in 0..<4 {
                catalogFence = await (created as? any MCPConnectionToolCatalogGuarding)?.toolCatalogFence()
                try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt)
                discovered = try await created.listTools()
                try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt)
                do {
                    if let catalogFence { try MCPReplyAuthority().adding(catalogFence).commit {} }
                    stableCatalog = true
                    break
                } catch { try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt) }
            }
            guard stableCatalog else { throw MCPError.cancelled }
            let observedFence = await (created as? any MCPConnectionRetirementObserving)?.retirementFence()
            try requireCurrentAttempt(identifier: identifier, generation: generation, attempt: attempt)
            if let observedFence { try MCPReplyAuthority().adding(observedFence).commit {} }
            let tools = discovered
                .filter { descriptor in
                    !config.disabledTools.contains(descriptor.name)
                        && config.enabledTools.map { $0.contains(descriptor.name) } != false
                }
                .map { descriptor in
                    MCPToolDescriptor(
                        serverIdentifier: identifier,
                        name: String(descriptor.name.prefix(256)),
                        description: Self.toolDescription(
                            base: descriptor.description,
                            customInstructions: config.customInstructions
                        ),
                        inputSchema: descriptor.inputSchema,
                        annotations: descriptor.annotations
                    )
                }
            let lease = Lease(id: UUID(), generation: generation, replyFence: MCPReplyFence(), toolCatalogFence: catalogFence,
                              establishedAt: ContinuousClock().now, connection: created, tools: tools, discoveredTools: discovered)
            // A new discovery can change tool schemas or annotations even when
            // the connection settings are identical. Prior approvals must not
            // be reused with the newly discovered tool catalog.
            nextConfigurationVersion &+= 1
            configurationVersions[identifier] = nextConfigurationVersion
            leases[identifier] = lease
            inFlight.removeValue(forKey: identifier)
            statuses[identifier] = .connected
            revision &+= 1
            if let observedFence {
                retirementWatchers[identifier] = Task { [weak self] in
                    await observedFence.waitForInvalidation()
                    guard !Task.isCancelled else { return }
                    if let self { await self.retireInBackground(lease, identifier: identifier) }
                }
            }
            if let catalogFence {
                toolCatalogWatchers[identifier] = Task { [weak self] in
                    await catalogFence.waitForInvalidation()
                    guard !Task.isCancelled else { return }
                    if let self { await self.retireInBackground(lease, identifier: identifier) }
                }
            }
            return lease
        } catch {
            if inFlight[identifier]?.id == attempt && generations[identifier] == generation {
                inFlight.removeValue(forKey: identifier)
                statuses[identifier] = .error(Self.sanitizedError(error))
                revision &+= 1
            }
            if let connection { await connection.close() }
            throw error
        }
    }

    /// Invalidates synchronously before any close can suspend this actor.
    private func invalidate(identifier: String) -> (any MCPConnection)? {
        retirementWatchers.removeValue(forKey: identifier)?.cancel()
        toolCatalogWatchers.removeValue(forKey: identifier)?.cancel()
        reconnectTasks.removeValue(forKey: identifier)?.task.cancel()
        let lease = leases.removeValue(forKey: identifier)
        lease?.replyFence.invalidate()
        nextGeneration &+= 1
        generations[identifier] = nextGeneration
        inFlight.removeValue(forKey: identifier)?.task.cancel()
        if let config = configs[identifier] { statuses[identifier] = config.enabled ? .connecting : .disabled }
        else { statuses.removeValue(forKey: identifier) }
        return lease?.connection
    }

    private func retireInBackground(_ lease: Lease, identifier: String) {
        guard isCurrent(lease, identifier: identifier), let config = configs[identifier], config.enabled else { return }
        let elapsed = lease.establishedAt.duration(to: ContinuousClock().now)
        let streak = elapsed < .seconds(30) ? min((rapidRetirements[identifier] ?? 0) + 1, 6) : 0
        rapidRetirements[identifier] = streak
        let initialDelay = streak <= 1 ? 0 : min(1 << (streak - 2), 30)
        retirementWatchers.removeValue(forKey: identifier)
        let oldVersion = configurationVersions[identifier]
        let connection = invalidate(identifier: identifier)
        nextConfigurationVersion &+= 1; configurationVersions[identifier] = nextConfigurationVersion
        revision &+= 1
        onBackgroundCatalogChange(.init(snapshot: currentCatalogSnapshot(), retiredServerIdentifier: identifier,
                                        retiredConfigurationVersion: oldVersion))
        let closeID = UUID()
        if let connection {
            let task = Task { await connection.close() }
            closingRetired[identifier] = (closeID, task)
        }
        scheduleRecovery(identifier: identifier, config: config, generation: generations[identifier], id: UUID(), delay: initialDelay, nextDelay: 1)
    }

    private func scheduleRecovery(identifier: String, config: MCPServerConfig, generation: UInt64?, id: UUID, delay: Int, nextDelay: Int) {
        let task = Task { [weak self] in
            if delay > 0 { do { try await Task.sleep(for: .seconds(delay)) } catch { return } }
            guard !Task.isCancelled, let self else { return }
            await self.attemptRecovery(identifier: identifier, config: config, generation: generation, id: id, nextDelay: nextDelay)
        }
        reconnectTasks[identifier] = (id, task)
    }

    private func attemptRecovery(identifier: String, config: MCPServerConfig, generation: UInt64?, id: UUID, nextDelay: Int) async {
        guard !Task.isCancelled, reconnectTasks[identifier]?.id == id, generations[identifier] == generation,
              configs[identifier] == config, config.enabled else { return }
        do {
            _ = try await connectAndDiscover(identifier: identifier, force: false)
            guard reconnectTasks[identifier]?.id == id, generations[identifier] == generation else { return }
            reconnectTasks.removeValue(forKey: identifier)
            onBackgroundCatalogChange(.init(snapshot: currentCatalogSnapshot(), retiredServerIdentifier: nil,
                                            retiredConfigurationVersion: nil))
        } catch {
            guard !Task.isCancelled, reconnectTasks[identifier]?.id == id, generations[identifier] == generation,
                  configs[identifier] == config else { return }
            onBackgroundCatalogChange(.init(snapshot: currentCatalogSnapshot(), retiredServerIdentifier: nil,
                                            retiredConfigurationVersion: nil))
            scheduleRecovery(identifier: identifier, config: config, generation: generation, id: id,
                             delay: nextDelay, nextDelay: min(nextDelay * 2, 30))
        }
    }

    private func requireCurrentAttempt(identifier: String, generation: UInt64, attempt: UUID) throws {
        try Task.checkCancellation()
        guard generations[identifier] == generation, inFlight[identifier]?.id == attempt,
              inFlight[identifier]?.generation == generation, configs[identifier]?.enabled == true else { throw MCPError.cancelled }
    }

    private func isCurrent(_ lease: Lease, identifier: String) -> Bool {
        generations[identifier] == lease.generation && leases[identifier]?.id == lease.id && configs[identifier]?.enabled == true
    }

    private func requireCurrent(_ lease: Lease, identifier: String) throws {
        try Task.checkCancellation()
        guard isCurrent(lease, identifier: identifier) else { throw MCPError.cancelled }
    }

    private static func sanitizedError(_ error: Error) -> String {
        String(error.localizedDescription
            .unicodeScalars
            .map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
            .joined()
            .prefix(1_000))
    }

    private static func toolDescription(base: String?, customInstructions: String) -> String? {
        let instructions = boundedSanitize(customInstructions)
        let description = boundedSanitize(base)
        let parts = [instructions, description].compactMap { value in
            value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? value : nil
        }
        return parts.isEmpty ? nil : String(parts.joined(separator: "\n\n").prefix(16_384))
    }

    private static func isConnectionFailure(_ error: Error, transport: MCPTransportConfiguration) -> Bool {
        if error is MCPAuthorizationError { return false }
        guard let error = error as? MCPError else { return true }
        switch error {
        case .rpc, .toolDisabled, .unknownTool, .capabilityUnavailable, .rateLimited: return false
        case .cancelled, .timeout:
            if case .streamableHTTP = transport { return false }
            return true
        default: return true
        }
    }

    private static let changedDuringToolCall = MCPError.unavailable(
        "MCP settings changed during the tool call. Its remote outcome may be unknown; check before retrying."
    )
}
