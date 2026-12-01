import Foundation

public actor MCPConfigurationStore {
    private let url: URL
    private let mutationGate = MCPConfigurationMutationGate()
    private let mutationQueued: @Sendable () -> Void
    private var credentialGeneration: UInt64 = 0
    public init(url: URL) { self.url = url; mutationQueued = {} }
    init(url: URL, mutationQueued: @escaping @Sendable () -> Void) { self.url = url; self.mutationQueued = mutationQueued }

    public func load() throws -> [MCPServerConfig] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let values = try JSONDecoder().decode([MCPServerConfig].self, from: Data(contentsOf: url))
        try MCPServerConfig.validateUnique(values)
        return values
    }

    public func save(_ values: [MCPServerConfig]) async throws {
        let generation = credentialGeneration
        mutationQueued()
        try await mutationGate.run { [self] in try await self.persistIfCredentialGeneration(values, generation: generation) }
    }

    private func persistIfCredentialGeneration(_ values: [MCPServerConfig], generation: UInt64) throws {
        guard credentialGeneration == generation else { throw MCPAccountLifecycleError.concurrentMutation }
        try persist(values)
    }

    private func persist(_ values: [MCPServerConfig]) throws {
        try MCPServerConfig.validateUnique(values)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(values).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    @discardableResult
    public func upsert(_ value: MCPServerConfig) async throws -> [MCPServerConfig] {
        let generation = credentialGeneration
        mutationQueued()
        return try await mutationGate.run { [self] in try await self.upsertIsolated(value, credentialGeneration: generation) }
    }

    private func upsertIsolated(_ value: MCPServerConfig, credentialGeneration expected: UInt64) throws -> [MCPServerConfig] {
        guard credentialGeneration == expected else { throw MCPAccountLifecycleError.concurrentMutation }
        var values = try load()
        if let index = values.firstIndex(where: { $0.id == value.id }) {
            values[index] = value
        } else {
            values.append(value)
        }
        values.sort { $0.identifier < $1.identifier }
        try persist(values)
        return values
    }

    @discardableResult
    public func remove(id: UUID) async throws -> [MCPServerConfig] {
        try await mutationGate.run { [self] in try await self.removeIsolated(id: id) }
    }

    private func removeIsolated(id: UUID) throws -> [MCPServerConfig] {
        var values = try load()
        values.removeAll { $0.id == id }
        try persist(values)
        return values
    }

    /// Serializes the external-reference check and deletion with writes made
    /// through this store instance. Independent processes are not coordinated.
    public func removeCredentialIfUnreferenced(_ reference: String,
                                                operation: @escaping @Sendable () async throws -> Void) async throws -> Bool {
        try await mutationGate.run { [self] in
            let configs = try await self.load()
            guard !configs.contains(where: { Self.references($0.transport).contains(reference) }) else { return false }
            do {
                try await operation()
                await self.didRemoveCredential()
            } catch {
                // An external store may delete successfully and then report
                // failure; reject writes queued against the earlier snapshot.
                await self.didRemoveCredential()
                throw error
            }
            return true
        }
    }

    private func didRemoveCredential() { credentialGeneration &+= 1 }

    private static func references(_ transport: MCPTransportConfiguration) -> [String] {
        switch transport {
        case .stdio(_, _, let references, _): return Array(references.values)
        case .streamableHTTP(_, let references), .legacySSE(_, let references): return Array(references.values)
        }
    }
}
