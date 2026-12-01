import Foundation

/// Coordinates access, refresh and removal of each opaque MCP credential.
/// The host supplies a protected vault; the encoded record must never be
/// persisted in the display-safe account or server configuration files.
public actor MCPOAuthCredentialStore {
    public typealias Read = @Sendable (String) async throws -> String
    public typealias Write = @Sendable (String, String) async throws -> Void
    public typealias Remove = @Sendable (String) async throws -> Void

    private static let prefix = "filicon-mcp-oauth-v1:"
    private static let boundPrefix = "filicon-mcp-header-v1:"
    private let read: Read
    private let write: Write
    private let removeValue: Remove
    private let flow: MCPOAuthFlowCoordinator
    private let now: @Sendable () -> Date
    private var gates: [String: MCPConfigurationMutationGate] = [:]
    private var pendingWrites: [String: String] = [:]

    public init(read: @escaping Read, write: @escaping Write, remove: @escaping Remove,
                flow: MCPOAuthFlowCoordinator, now: @escaping @Sendable () -> Date = Date.init) {
        self.read = read; self.write = write; self.removeValue = remove; self.flow = flow; self.now = now
    }

    public func storeOpaque(_ value: String, reference: String) async throws {
        let gate = gate(for: reference)
        try await gate.run { [self] in try await self.storeOpaqueIsolated(value, reference: reference) }
    }

    public func storeAuthorization(_ value: String, resourceEndpoint: URL, reference: String) async throws {
        let gate = gate(for: reference)
        try await gate.run { [self] in try await self.storeAuthorizationIsolated(value, resourceEndpoint: resourceEndpoint, reference: reference) }
    }

    public func storeOAuth(_ token: MCPOAuthToken, tokenEndpoint: URL, clientID: String, resourceEndpoint: URL, reference: String) async throws {
        let gate = gate(for: reference)
        try await gate.run { [self] in
            try await self.storeOAuthIsolated(token, tokenEndpoint: tokenEndpoint, clientID: clientID, resourceEndpoint: resourceEndpoint, reference: reference)
        }
    }

    public func authorization(reference: String, resourceEndpoint: URL? = nil) async throws -> String {
        let gate = gate(for: reference)
        return try await gate.run { [self] in try await self.resolve(reference: reference, resourceEndpoint: resourceEndpoint, rejected: nil, forced: false) ?? "" }
    }

    /// Returns nil for credentials without a refresh token. Comparing the
    /// rejected header avoids rotating twice for concurrent 401 responses.
    public func refresh(reference: String, resourceEndpoint: URL? = nil, rejectedAuthorization: String) async throws -> String? {
        let gate = gate(for: reference)
        return try await gate.run { [self] in try await self.resolve(reference: reference, resourceEndpoint: resourceEndpoint, rejected: rejectedAuthorization, forced: true) }
    }

    public func remove(reference: String) async throws {
        let gate = gate(for: reference)
        try await gate.run { [self] in try await self.removeIsolated(reference: reference) }
    }

    private func gate(for reference: String) -> MCPConfigurationMutationGate {
        if let gate = gates[reference] { return gate }
        let gate = MCPConfigurationMutationGate(); gates[reference] = gate; return gate
    }

    private func storeOpaqueIsolated(_ value: String, reference: String) async throws {
        pendingWrites.removeValue(forKey: reference)
        try await write(reference, value)
    }

    private func storeAuthorizationIsolated(_ value: String, resourceEndpoint: URL, reference: String) async throws {
        guard MCPServerConfig.isSecureEndpoint(resourceEndpoint), !value.isEmpty, value.utf8.count <= 8_192,
              value.unicodeScalars.allSatisfy({ $0.value == 0x09 || ($0.value >= 0x20 && $0.value <= 0x7e) }) else {
            throw MCPError.invalidConfiguration("Invalid MCP authorization value or destination.")
        }
        let record = BoundHeader(resourceEndpoint: resourceEndpoint, value: value)
        let encoded = Self.boundPrefix + (try JSONEncoder().encode(record)).base64EncodedString()
        pendingWrites.removeValue(forKey: reference)
        try await write(reference, encoded)
    }

    private func storeOAuthIsolated(_ token: MCPOAuthToken, tokenEndpoint: URL, clientID: String, resourceEndpoint: URL, reference: String) async throws {
        let record = try Record(token: token, tokenEndpoint: tokenEndpoint, clientID: clientID, resourceEndpoint: resourceEndpoint, now: now())
        try await write(reference, try record.encoded())
    }

    private func removeIsolated(reference: String) async throws {
        // Never replay a rotated token after logout, even if removal reports an
        // ambiguous failure and the durable cleanup journal must retry.
        pendingWrites.removeValue(forKey: reference)
        try await removeValue(reference)
    }

    private func resolve(reference: String, resourceEndpoint: URL?, rejected: String?, forced: Bool) async throws -> String? {
        if let pending = pendingWrites[reference] {
            try await write(reference, pending)
            pendingWrites.removeValue(forKey: reference)
        }
        let value = try await read(reference)
        if value.hasPrefix(Self.boundPrefix) {
            guard value.utf8.count <= 20_000,
                  let bytes = Data(base64Encoded: String(value.dropFirst(Self.boundPrefix.count))),
                  let header = try? JSONDecoder().decode(BoundHeader.self, from: bytes),
                  MCPServerConfig.isSecureEndpoint(header.resourceEndpoint),
                  let resourceEndpoint, resourceEndpoint == header.resourceEndpoint,
                  !header.value.isEmpty, header.value.utf8.count <= 8_192,
                  header.value.unicodeScalars.allSatisfy({ $0.value == 0x09 || ($0.value >= 0x20 && $0.value <= 0x7e) }) else {
                throw MCPOAuthFlowError.invalidConfiguration("credential destination changed; sign in again")
            }
            return forced ? nil : header.value
        }
        guard value.hasPrefix(Self.prefix) else { return forced ? nil : value }
        let record = try Record.decode(value)
        guard let resourceEndpoint, resourceEndpoint == record.resourceEndpoint else {
            throw MCPOAuthFlowError.invalidConfiguration("credential destination changed; sign in again")
        }
        let header = "Bearer \(record.accessToken)"
        if forced, let rejected, rejected != header { return header }
        let due = record.refreshAfter.map { now() >= $0 } ?? false
        guard forced || due else { return header }
        guard let refreshToken = record.refreshToken else {
            if forced { return nil }
            throw MCPOAuthFlowError.expired
        }
        let token = try await flow.refresh(tokenEndpoint: record.tokenEndpoint, clientID: record.clientID, refreshToken: refreshToken)
        let updated = try Record(token: token, tokenEndpoint: record.tokenEndpoint, clientID: record.clientID,
                                 resourceEndpoint: record.resourceEndpoint, now: now(), previousRefreshToken: refreshToken)
        let encoded = try updated.encoded()
        // A provider may invalidate the old refresh token as soon as it sends
        // the response. Keep the new record for an idempotent retry if vault
        // persistence fails or reports an ambiguous result.
        pendingWrites[reference] = encoded
        try await write(reference, encoded)
        pendingWrites.removeValue(forKey: reference)
        return "Bearer \(updated.accessToken)"
    }

    private struct BoundHeader: Codable {
        let resourceEndpoint: URL
        let value: String
    }

    private struct Record: Codable {
        let version: Int
        let tokenEndpoint: URL
        let clientID: String
        let resourceEndpoint: URL
        let accessToken: String
        let refreshToken: String?
        let refreshAfter: Date?

        init(token: MCPOAuthToken, tokenEndpoint: URL, clientID: String, resourceEndpoint: URL, now: Date, previousRefreshToken: String? = nil) throws {
            version = 1; self.tokenEndpoint = tokenEndpoint; self.clientID = clientID
            self.resourceEndpoint = resourceEndpoint
            let effectiveRefreshToken = token.refreshToken ?? previousRefreshToken
            accessToken = token.accessToken; refreshToken = effectiveRefreshToken
            refreshAfter = token.expiresIn.map {
                now.addingTimeInterval(max(0, $0 - (effectiveRefreshToken == nil ? 0 : min(60, $0 * 0.1))))
            }
            try validate()
        }

        func validate() throws {
            guard version == 1, MCPOAuthEndpointPolicy.secureTokenEndpoint(tokenEndpoint), MCPServerConfig.isSecureEndpoint(resourceEndpoint),
                  !clientID.isEmpty, clientID.utf8.count <= 1_024,
                  !clientID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !accessToken.isEmpty, accessToken.utf8.count <= 8_185,
                  accessToken.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }),
                  refreshToken.map({ !$0.isEmpty && $0.utf8.count <= 65_536 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) != false,
                  refreshAfter?.timeIntervalSinceReferenceDate.isFinite != false else {
                throw MCPOAuthFlowError.invalidConfiguration("stored credential")
            }
        }

        func encoded() throws -> String { MCPOAuthCredentialStore.prefix + (try JSONEncoder().encode(self)).base64EncodedString() }
        static func decode(_ value: String) throws -> Record {
            guard value.utf8.count <= 300_000,
                  let data = Data(base64Encoded: String(value.dropFirst(MCPOAuthCredentialStore.prefix.count))) else {
                throw MCPOAuthFlowError.invalidConfiguration("stored credential")
            }
            do { let record = try JSONDecoder().decode(Record.self, from: data); try record.validate(); return record }
            catch { throw MCPOAuthFlowError.invalidConfiguration("stored credential; sign in again") }
        }
    }
}
