import Foundation

public protocol MCPTransport: Sendable {
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse
    func notify(_ notification: MCPRPCNotification) async throws
    func close() async
}

public protocol MCPInteractiveTransport: MCPTransport {
    func request(_ request: MCPRPCRequest, timeout: Duration,
                 serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse
}

public protocol MCPTransportHealthChecking: MCPTransport {
    func checkHealth() async throws
}

public protocol MCPTransportRetirementObserving: MCPTransport {
    func retirementFence() async -> MCPReplyFence?
}

/// Deliver verified change notifications to this feed before allowing a
/// later authorized handoff to use the invalidated content.
public protocol MCPTransportContentChangeTracking: MCPTransport {
    func setContentChangeFeed(_ feed: MCPContentChangeFeed) async
}

/// Legacy streamable HTTP can decline its independent notification stream.
/// Registration and disconnect invalidation must share one synchronous gate.
protocol MCPTransportLegacyEventMonitoring: MCPTransport {
    func makeLiveResourceWatch(uri: String, feed: MCPContentChangeFeed) async throws -> MCPResourceChangeWatch?
    func legacyEventStreamAvailable() async -> Bool
}

/// A guarded transport must commit the authority at the actual synchronous
/// handoff to its I/O subsystem, without an asynchronous gap after the check.
public protocol MCPGuardedTransport: MCPTransport {
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse
}

func encodeLine<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    guard !data.contains(0x0A), !data.contains(0x0D) else { throw MCPError.malformedMessage("embedded newline") }
    return data
}

func boundedSanitize(_ input: String?, limit: Int = 2_000) -> String? {
    guard let input else { return nil }
    let cleaned = input.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined().replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard !cleaned.isEmpty else { return nil }
    return String(cleaned.prefix(limit))
}
