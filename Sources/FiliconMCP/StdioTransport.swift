import Foundation

public typealias MCPSecretResolver = @Sendable (String) async throws -> String

private struct MCPStdioCancellation: Encodable {
    struct Parameters: Encodable {
        let requestId: Int
        let reason = "Client cancelled request"
    }
    let jsonrpc = "2.0"
    let method = "notifications/cancelled"
    let params: Parameters
    init(id: Int) { params = .init(requestId: id) }
}

private struct MCPStdioServerCancellation: Decodable {
    struct Parameters: Decodable { let requestId: MCPServerRequestID }
    let params: Parameters
}

private final class MCPStdioWriteHandoff: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    func mark() { lock.lock(); started = true; lock.unlock() }
    func hasStarted() -> Bool { lock.lock(); defer { lock.unlock() }; return started }
}

/// The pipe write can complete before its awaiting actor task is scheduled.
/// Record delivery on the writer queue so a peer may safely reuse an ID after
/// receiving the reply, even when actor bookkeeping has not resumed yet.
private final class MCPStdioPingWriteReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var handedOff = false
    private var delivered = false
    func markHandoff() { lock.lock(); handedOff = true; lock.unlock() }
    func complete(_ succeeded: Bool) { if succeeded { lock.lock(); delivered = true; lock.unlock() } }
    func hasHandedOff() -> Bool { lock.lock(); defer { lock.unlock() }; return handedOff }
    func wasDelivered() -> Bool { lock.lock(); defer { lock.unlock() }; return delivered }
}

public actor MCPStdioTransport: MCPGuardedTransport, MCPInteractiveTransport, MCPTransportHealthChecking, MCPTransportRetirementObserving, MCPTransportContentChangeTracking {
    public static let maximumMessageBytes = 4 * 1_024 * 1_024
    public static let maximumStderrBytes = 64 * 1_024

    private enum EarlyServerEvent {
        case request(Data)
        case cancellation(Data)
        var size: Int {
            switch self { case .request(let data), .cancellation(let data): return data.count }
        }
    }

    private struct Pending {
        let owner: UUID
        let permitsCancellationNotification: Bool
        let continuation: CheckedContinuation<MCPRPCResponse, any Error>
        let timeout: Task<Void, Never>
        let interactionHandler: MCPServerRequestHandler?
        let interactionAuthority: MCPReplyAuthority
        let interactionFence: MCPReplyFence
        var writeTask: Task<Void, Never>?
        var writeComplete = false
        var response: MCPRPCResponse?
        var earlyServerEvents: [EarlyServerEvent] = []
    }

    private struct ServerInteraction {
        let owner: UUID
        let token: UUID
        let task: Task<Void, Never>
        let fence: MCPReplyFence
        var writing = false
        var cancelled = false
    }

    private enum WireEra { case negotiating, legacy, modern }
    private struct ServerPing {
        let token: UUID
        let task: Task<Void, Never>
        let fence: MCPReplyFence
        let receipt: MCPStdioPingWriteReceipt
        var deferred: MCPServerRequest?
        var started = false
        var cancelled = false
    }

    private struct RetiredResourceSubscription {
        let uri: String
        var awaitingAcknowledgment: MCPModernToolsSubscription?
    }

    private let executable: String
    private let arguments: [String]
    private let environmentReferences: [String: String]
    private let workingDirectory: String?
    private let resolver: MCPSecretResolver
    private let startupGate = MCPConfigurationMutationGate()
    private let legacyRequestGate = MCPConfigurationMutationGate()
    private var legacyInteractions = false
    private var wireEra: WireEra = .negotiating
    private var initialLegacyToolCatalogEstablished = false
    private var initialLegacyToolCatalogGeneration: UInt64 = 0
    private var process: Process?
    private var probing = false
    private var exitedProbeProcess: Process?
    private var input: FileHandle?
    private var writer: MCPStdioWriter?
    private var stdoutReader: MCPStdioReader?
    private var stderrReader: MCPStdioReader?
    private var stdout = Data()
    private var stderr = Data()
    private var stdoutEOF = false
    private var exitStatus: Int32?
    private var exitDrain: Task<Void, Never>?
    private var pending: [Int: Pending] = [:]
    private var serverRequests: [MCPServerRequestID: ServerInteraction] = [:]
    private var serverPings: [MCPServerRequestID: ServerPing] = [:]
    private var retiredProbeIDs: Set<Int> = []
    private var completedProbeTimeouts: Set<UUID> = []
    private let transportFence = MCPReplyFence()
    private var contentChanges: MCPContentChangeFeed?
    private var subscription: (id: Int, state: MCPModernToolsSubscription, ready: MCPInteractionDeadline<Void>)?
    private var subscriptionStart: MCPInteractionDeadline<Void>?
    private var resourceSubscriptions: [Int: (uri: String, state: MCPModernToolsSubscription, ready: MCPInteractionDeadline<Void>, startup: MCPInteractionDeadline<Void>)] = [:]
    private var retiredResourceSubscriptions: [Int: RetiredResourceSubscription] = [:]
    private var retiredResourceSubscriptionBytes = 0
    private var requestDeadlines: [UUID: MCPInteractionDeadline<MCPRPCResponse>] = [:]
    private var notificationDeadlines: [UUID: MCPInteractionDeadline<Void>] = [:]
    private var closed = false
    private var terminalError: MCPError?

    public init(executable: String, arguments: [String] = [], environmentReferences: [String: String] = [:], workingDirectory: String? = nil, secretResolver: @escaping MCPSecretResolver = { _ in throw MCPError.unavailable("Secret resolver is not configured.") }) {
        self.executable = executable; self.arguments = arguments; self.environmentReferences = environmentReferences; self.workingDirectory = workingDirectory; self.resolver = secretResolver
    }

    public func setContentChangeFeed(_ feed: MCPContentChangeFeed) { contentChanges = feed }

    /// Before the first legacy catalog is published, initialization can emit
    /// legitimate changes. A caller must repeat discovery if one arrived
    /// during its read; once published, changes retire the connection.
    func initialLegacyToolCatalogToken() throws -> UInt64? {
        guard !closed else { throw terminalError ?? .cancelled }
        guard wireEra == .legacy, !initialLegacyToolCatalogEstablished else { return nil }
        return initialLegacyToolCatalogGeneration
    }

    func commitInitialLegacyToolCatalog(_ generation: UInt64) throws -> Bool {
        guard !closed else { throw terminalError ?? .cancelled }
        guard wireEra == .legacy, generation == initialLegacyToolCatalogGeneration else { return false }
        initialLegacyToolCatalogEstablished = true
        return true
    }

    public func request(_ request: MCPRPCRequest, timeout: Duration = .seconds(30)) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: nil, handler: nil)
    }

    func enableLegacyInteractions() throws {
        guard !closed else { throw terminalError ?? .cancelled }
        guard pending.isEmpty, requestDeadlines.isEmpty else {
            throw MCPError.unavailable("Cannot enable stdio interactions while another request is active.")
        }
        legacyInteractions = true
    }

    func selectLegacyWireEra() throws {
        guard !closed else { throw terminalError ?? .cancelled }
        guard pending.isEmpty, requestDeadlines.isEmpty else { throw MCPError.unavailable("Cannot change MCP protocol while a request is active.") }
        wireEra = .legacy
    }

    func selectModernWireEra() throws {
        guard !closed else { throw terminalError ?? .cancelled }
        guard pending.isEmpty, requestDeadlines.isEmpty, serverPings.isEmpty else {
            throw MCPError.malformedMessage("Legacy server request during modern protocol discovery")
        }
        wireEra = .modern
    }

    public func request(_ request: MCPRPCRequest, timeout: Duration,
                        serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: nil, handler: serverRequestHandler)
    }

    /// Probe only a fresh process. A timeout is recoverable only after its whole
    /// request was written; a single late response is then safely discarded.
    func discoverProbe(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        guard request.method == "server/discover", process == nil, pending.isEmpty, requestDeadlines.isEmpty, !closed else {
            throw MCPError.unavailable("MCP discovery requires a fresh stdio connection.")
        }
        probing = true
        defer { probing = false }
        return try await self.request(request, timeout: timeout, authority: nil, handler: nil, isProbe: true)
    }

    /// An exiting legacy server may reject an unknown pre-initialize method by
    /// closing stdout. Do not launch a replacement until that child has exited.
    func replacementAfterProbeExit() async throws -> MCPStdioTransport? {
        guard let previous = exitedProbeProcess else { return nil }
        for _ in 0..<100 {
            try Task.checkCancellation()
            if !previous.isRunning {
                exitedProbeProcess = nil
                return MCPStdioTransport(executable: executable, arguments: arguments,
                    environmentReferences: environmentReferences, workingDirectory: workingDirectory, secretResolver: resolver)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func startModernToolsSubscription(_ rpc: MCPRPCRequest) async throws {
        try await startIfNeeded()
        guard !closed, let writer, subscription == nil, pending[rpc.id] == nil,
              !retiredProbeIDs.contains(rpc.id), rpc.method == "subscriptions/listen" else {
            throw MCPError.capabilityUnavailable("MCP stdio subscription cannot be started.")
        }
        let ready = MCPInteractionDeadline<Void>(), startup = MCPInteractionDeadline<Void>()
        let requested = Set(rpc.params?.objectValue?["notifications"]?.objectValue?.compactMap { $0.value == .bool(true) ? $0.key : nil } ?? [])
        let state = MCPModernToolsSubscription(id: rpc.id, fence: transportFence, ready: ready, requested: requested, changes: contentChanges)
        subscription = (rpc.id, state, ready); subscriptionStart = startup
        defer { if subscriptionStart === startup { subscriptionStart = nil } }
        let line = try encodeLine(rpc) + Data([0x0A]), fence = transportFence
        do {
            try await withTaskCancellationHandler {
                try await startup.run(seconds: 10) {
                    try await writer.write(line, authority: MCPReplyAuthority().adding(fence))
                    try await ready.run(seconds: 10) {
                        try await Task.sleep(for: .seconds(600))
                        throw MCPError.timeout
                    }
                }
            } onCancel: { fence.invalidate() }
            guard !closed else { throw terminalError ?? .cancelled }
            try MCPReplyAuthority().adding(fence).commit {}
        } catch {
            if !closed { terminate(error: (error as? MCPError) ?? .cancelled) }
            throw error
        }
    }

    func startModernResourceSubscription(_ rpc: MCPRPCRequest, uri: String,
                                         authority: MCPReplyAuthority) async throws -> Bool {
        try await startIfNeeded()
        guard !closed, let writer, pending[rpc.id] == nil, subscription?.id != rpc.id,
              resourceSubscriptions[rpc.id] == nil, retiredResourceSubscriptions[rpc.id] == nil,
              resourceSubscriptions.count < 1_000, rpc.method == "subscriptions/listen" else {
            throw MCPError.capabilityUnavailable("MCP stdio resource subscription cannot be started.")
        }
        let ready = MCPInteractionDeadline<Void>(), startup = MCPInteractionDeadline<Void>()
        let state = MCPModernToolsSubscription(id: rpc.id, fence: transportFence, ready: ready,
            requested: [], requestedResources: [uri], changes: contentChanges)
        let line = try encodeLine(rpc) + Data([0x0A]), fence = transportFence
        resourceSubscriptions[rpc.id] = (uri, state, ready, startup)
        let startFence = MCPReplyFence(), handoff = MCPStdioWriteHandoff()
        do {
            try await withTaskCancellationHandler {
                try await startup.run(seconds: 10) {
                    try await writer.write(line, authority: authority.adding(fence).adding(startFence), onHandoff: { handoff.mark() })
                    try await ready.run(seconds: 10) {
                        try await Task.sleep(for: .seconds(600)); throw MCPError.timeout
                    }
                }
            } onCancel: { startFence.invalidate() }
            guard !closed else { throw terminalError ?? .cancelled }
            try authority.adding(fence).commit {}
            if state.honorsResource(uri) { return true }
            await cancelModernResourceSubscription(rpc.id)
            return false
        } catch {
            startFence.invalidate()
            let expectedCancellation = error is CancellationError || (error as? MCPError) == .cancelled || (error as? MCPError) == .timeout
            if !expectedCancellation || writer.isClosed || (try? MCPReplyAuthority().adding(fence).commit {}) == nil {
                if !closed { terminate(error: (error as? MCPError) ?? .cancelled) }
            } else if handoff.hasStarted() {
                // A cancellation can race a complete write and a late ack.
                // Send the cancellation from an independent task after moving
                // the request to the bounded retired-subscription table.
                await Task { [self] in await cancelModernResourceSubscription(rpc.id) }.value
            } else {
                resourceSubscriptions.removeValue(forKey: rpc.id)
                ready.cancel(); startup.cancel()
            }
            throw error
        }
    }

    func cancelModernResourceSubscription(_ id: Int) async {
        guard let entry = resourceSubscriptions.removeValue(forKey: id) else { return }
        entry.ready.cancel(); entry.startup.cancel()
        guard !closed, let writer else { return }
        guard retiredResourceSubscriptions.count < 10_000,
              entry.uri.utf8.count + 16 <= 4 * 1_024 * 1_024 - retiredResourceSubscriptionBytes else {
            terminate(error: .outputLimitExceeded); return
        }
        retiredResourceSubscriptions[id] = .init(uri: entry.uri,
            awaitingAcknowledgment: entry.state.hasAcknowledged() ? nil : entry.state)
        retiredResourceSubscriptionBytes += entry.uri.utf8.count + 16
        do {
            let line = try encodeLine(MCPStdioCancellation(id: id)) + Data([0x0A])
            try await writer.write(line, authority: MCPReplyAuthority().adding(transportFence))
        } catch { if !closed { terminate(error: .unavailable("MCP stdin write failed.")) } }
    }

    public func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                        serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        guard serverRequestHandler == nil || legacyInteractions else {
            throw MCPError.capabilityUnavailable("Server requests over stdio are not supported.")
        }
        return try await self.request(request, timeout: timeout, authority: Optional(authority), handler: serverRequestHandler)
    }

    private func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority?,
                         handler: MCPServerRequestHandler?, isProbe: Bool = false) async throws -> MCPRPCResponse {
        guard handler == nil || legacyInteractions else { throw MCPError.capabilityUnavailable("Server requests over stdio are not supported.") }
        let id = UUID(), deadline = MCPInteractionDeadline<MCPRPCResponse>()
        let requiresSubscription = subscription != nil
        let serialize = legacyInteractions && !isProbe
        requestDeadlines[id] = deadline
        defer { requestDeadlines.removeValue(forKey: id); completedProbeTimeouts.remove(id) }
        let components = timeout.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        do {
            let response = try await deadline.run(seconds: seconds + (isProbe ? 10 : 0)) { [self] in
                if serialize {
                    return try await legacyRequestGate.run { [self] in
                        try await performRequest(request, timeout: timeout, owner: id, authority: authority, handler: handler, isProbe: isProbe)
                    }
                }
                return try await performRequest(request, timeout: timeout, owner: id, authority: authority, handler: handler, isProbe: isProbe)
            }
            if requiresSubscription {
                guard !closed else { throw terminalError ?? .cancelled }
                try MCPReplyAuthority().adding(transportFence).commit {}
            }
            return response
        } catch {
            if error as? MCPError == .timeout {
                if isProbe && !completedProbeTimeouts.contains(id) {
                    failRequest(request.id, owner: id, error: .timeout, terminate: true)
                    throw MCPError.unavailable("MCP discovery could not start in time.")
                }
                failRequest(request.id, owner: id, error: .timeout, terminate: true)
            } else if error is CancellationError {
                cancelRequest(request.id, owner: id)
            }
            throw error
        }
    }

    private func performRequest(_ request: MCPRPCRequest, timeout: Duration, owner: UUID,
                                authority: MCPReplyAuthority?, handler: MCPServerRequestHandler?, isProbe: Bool) async throws -> MCPRPCResponse {
        try Task.checkCancellation()
        try await startIfNeeded()
        try Task.checkCancellation()
        guard !closed, let writer else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        let line = try encodeLine(request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MCPRPCResponse, any Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: MCPError.cancelled); return }
                guard pending[request.id] == nil, !retiredProbeIDs.contains(request.id), subscription?.id != request.id,
                      resourceSubscriptions[request.id] == nil, retiredResourceSubscriptions[request.id] == nil else { continuation.resume(throwing: MCPError.malformedMessage("duplicate request id")); return }
                let timer = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    await self?.timeoutRequest(request.id, owner: owner, isProbe: isProbe)
                }
                pending[request.id] = Pending(owner: owner, permitsCancellationNotification: request.method != "initialize",
                                              continuation: continuation, timeout: timer, interactionHandler: handler,
                                              interactionAuthority: authority ?? MCPReplyAuthority(), interactionFence: MCPReplyFence())
                let effectiveAuthority = (authority ?? MCPReplyAuthority()).adding(transportFence)
                let writeTask = Task { [weak self] in
                    do {
                        try await writer.write(line + Data([0x0A]), authority: effectiveAuthority)
                        await self?.finishWrite(request.id, owner: owner)
                    } catch let error as MCPError {
                        await self?.failRequest(request.id, owner: owner, error: error, terminate: true)
                    } catch is CancellationError {
                        await self?.failRequest(request.id, owner: owner, error: .cancelled, terminate: true)
                    } catch {
                        await self?.failRequest(request.id, owner: owner, error: .unavailable("MCP stdin write failed."), terminate: true)
                    }
                }
                pending[request.id]?.writeTask = writeTask
            }
        } onCancel: {
            Task { await self.cancelRequest(request.id, owner: owner) }
        }
    }

    public func notify(_ notification: MCPRPCNotification) async throws {
        let id = UUID(), deadline = MCPInteractionDeadline<Void>()
        notificationDeadlines[id] = deadline
        defer { notificationDeadlines.removeValue(forKey: id) }
        do { try await deadline.run(seconds: 30) { [self] in try await performNotification(notification) } }
        catch {
            if writer?.isClosed == true && !closed { terminate(error: .cancelled) }
            throw error
        }
    }

    private func performNotification(_ notification: MCPRPCNotification) async throws {
        try await startIfNeeded()
        try Task.checkCancellation()
        guard !closed, let writer else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        let line = try encodeLine(notification)
        do { try await writer.write(line + Data([0x0A]), authority: MCPReplyAuthority().adding(transportFence)) }
        catch is CancellationError {
            if writer.isClosed && !closed { terminate(error: .unavailable("MCP stdin write failed.")) }
            throw CancellationError()
        } catch {
            if !closed { terminate(error: .unavailable("MCP stdin write failed.")) }
            throw error
        }
    }

    public func close() async {
        if let subscription, let line = try? encodeLine(MCPStdioCancellation(id: subscription.id)) {
            writer?.close(cancellation: line + Data([0x0A]))
        }
        terminate(error: .cancelled)
    }
    public func checkHealth() async throws {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        try MCPReplyAuthority().adding(transportFence).commit {}
    }
    public func retirementFence() async -> MCPReplyFence? { transportFence }
    func modernListMonitoringAvailable(_ flag: String) -> Bool {
        !closed && subscription?.state.honors(flag) == true
    }
    public func boundedStderr() -> String { String(decoding: stderr, as: UTF8.self) }

    private func startIfNeeded() async throws {
        try await startupGate.run { [self] in try await startSerially() }
    }

    private func startSerially() async throws {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        if let process {
            if process.isRunning { return }
            let error = MCPError.processExited(process.terminationStatus)
            terminate(error: error)
            throw error
        }
        var environment: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        for (name, reference) in environmentReferences {
            environment[name] = try await resolver(reference)
            try Task.checkCancellation()
            guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        }
        try Task.checkCancellation()
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        let process = Process(), stdin = Pipe(), out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments; process.environment = environment
        if let workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true) }
        process.standardInput = stdin; process.standardOutput = out; process.standardError = err
        process.terminationHandler = { [weak self] process in Task { await self?.processEnded(process.terminationStatus) } }
        let writer = try MCPStdioWriter(fileHandle: stdin.fileHandleForWriting)
        let stdoutReader: MCPStdioReader
        do {
            stdoutReader = try MCPStdioReader(fileHandle: out.fileHandleForReading, label: "com.filicon.mcp.stdout") { [weak self] event in
                await self?.receiveStdout(event)
            }
        } catch { writer.close(); throw error }
        let stderrReader: MCPStdioReader
        do {
            stderrReader = try MCPStdioReader(fileHandle: err.fileHandleForReading, label: "com.filicon.mcp.stderr") { [weak self] event in
                await self?.receiveStderr(event)
            }
        } catch { stdoutReader.close(); writer.close(); throw error }
        do { try process.run() }
        catch { stderrReader.close(); stdoutReader.close(); writer.close(); throw MCPError.unavailable(error.localizedDescription) }
        self.process = process; input = stdin.fileHandleForWriting; self.writer = writer
        self.stdoutReader = stdoutReader; self.stderrReader = stderrReader
    }

    private func receiveStdout(_ event: MCPStdioReader.Event) {
        guard !closed else { return }
        switch event {
        case .data(let data): consumeStdout(data)
        case .failure: terminate(error: .unavailable("MCP stdout read failed."))
        case .eof:
            guard stdout.isEmpty else { terminate(error: .malformedMessage("Incomplete MCP stdout line")); return }
            stdoutEOF = true
            scheduleExitDrain()
            finishAfterStdoutEOF()
        }
    }

    private func consumeStdout(_ data: Data) {
        stdout.append(data)
        while let newline = stdout.firstIndex(of: 0x0A) {
            guard stdout.distance(from: stdout.startIndex, to: newline) <= Self.maximumMessageBytes else {
                terminate(error: .outputLimitExceeded); return
            }
            var line = stdout[..<newline]; stdout.removeSubrange(...newline)
            if line.last == 0x0D { line = line.dropLast() }
            guard !line.isEmpty else { continue }
            do {
                let data = Data(line)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["jsonrpc"] as? String == "2.0" else { throw MCPError.malformedMessage("Invalid MCP stdout message") }
                if let methodValue = object["method"] {
                    guard let method = methodValue as? String, !method.isEmpty,
                          object["result"] == nil, object["error"] == nil,
                          object["params"] == nil || object["params"] is [String: Any] else {
                        throw MCPError.malformedMessage("Invalid MCP server notification")
                    }
                    if object.keys.contains("id") {
                        try receiveServerRequest(data)
                        continue
                    }
                    if (legacyInteractions || !serverPings.isEmpty) && method == "notifications/cancelled" {
                        try cancelServerRequest(data)
                        continue
                    }
                    if ((object["params"] as? [String: Any])?["_meta"] as? [String: Any])?["io.modelcontextprotocol/subscriptionId"] != nil {
                        let message = try JSONDecoder().decode(MCPJSONValue.self, from: data)
                        guard case .number(let value) = message.objectValue?["params"]?.objectValue?["_meta"]?.objectValue?["io.modelcontextprotocol/subscriptionId"],
                              let subscriptionID = Int(exactly: value) else { throw MCPError.malformedMessage("Invalid subscription correlation") }
                        if let retired = retiredResourceSubscriptions[subscriptionID] {
                            if method == "notifications/subscriptions/acknowledged", let state = retired.awaitingAcknowledgment {
                                try state.receive(data)
                                retiredResourceSubscriptions[subscriptionID]?.awaitingAcknowledgment = nil
                                continue
                            }
                            guard method == "notifications/resources/updated",
                                  retired.awaitingAcknowledgment == nil,
                                  message.objectValue?["params"]?.objectValue?["uri"] == .string(retired.uri) else {
                                throw MCPError.malformedMessage("Unexpected cancelled subscription notification")
                            }
                            continue
                        }
                        if let subscription, subscription.id == subscriptionID { try subscription.state.receive(data); continue }
                        guard let watched = resourceSubscriptions[subscriptionID] else { throw MCPError.malformedMessage("Invalid subscription correlation") }
                        try watched.state.receive(data)
                        continue
                    }
                    if let subscription, method == "notifications/subscriptions/acknowledged" || method == "notifications/tools/list_changed" {
                        try subscription.state.receive(data); continue
                    }
                    if method == "notifications/tools/list_changed" {
                        if wireEra == .legacy && !initialLegacyToolCatalogEstablished {
                            initialLegacyToolCatalogGeneration &+= 1
                            continue
                        }
                        throw MCPError.toolCatalogChanged
                    }
                    if wireEra == .legacy, method == "notifications/resources/list_changed" { contentChanges?.changed(.resources) }
                    if wireEra == .legacy, method == "notifications/prompts/list_changed" { contentChanges?.changed(.prompts) }
                    if wireEra == .legacy, method == "notifications/elicitation/complete",
                       let id = (object["params"] as? [String: Any])?["elicitationId"] as? String {
                        contentChanges?.urlInteractionCompleted(id: id)
                    }
                    if wireEra == .legacy, method == "notifications/resources/updated" {
                        guard let uri = (object["params"] as? [String: Any])?["uri"] as? String else {
                            throw MCPError.malformedMessage("Invalid resource update URI")
                        }
                        try MCPContentChangeFeed.validateResourceURI(uri)
                        try contentChanges?.resourceUpdated(uri: uri)
                    }
                    continue
                }
                let response = try JSONDecoder().decode(MCPRPCResponse.self, from: data)
                guard response.jsonrpc == "2.0", let id = response.id, (response.result == nil) != (response.error == nil) else { throw MCPError.malformedMessage("invalid or uncorrelated JSON-RPC response") }
                if let subscription, subscription.id == id { try subscription.state.receive(data); continue }
                if retiredResourceSubscriptions[id] != nil {
                    retiredResourceSubscriptions[id]?.awaitingAcknowledgment = nil
                    continue
                }
                if let watched = resourceSubscriptions[id] { try watched.state.receive(data); continue }
                if retiredProbeIDs.remove(id) != nil { continue }
                guard var item = pending[id], item.response == nil else { throw MCPError.malformedMessage("invalid or uncorrelated JSON-RPC response") }
                item.response = response
                item.interactionFence.invalidate()
                pending[id] = item
                cancelHandlingInteractions(owner: item.owner)
                finishPendingIfReady(id)
            } catch let error as MCPError { terminate(error: error); return }
            catch { terminate(error: .malformedMessage(error.localizedDescription)); return }
        }
        if stdout.count > Self.maximumMessageBytes { terminate(error: .outputLimitExceeded) }
    }

    private func receiveStderr(_ event: MCPStdioReader.Event) {
        guard !closed else { return }
        if case .data(let data) = event { consumeStderr(data) }
    }

    private func consumeStderr(_ data: Data) {
        if data.count >= Self.maximumStderrBytes { stderr = data.suffix(Self.maximumStderrBytes) }
        else { stderr.append(data); if stderr.count > Self.maximumStderrBytes { stderr.removeFirst(stderr.count - Self.maximumStderrBytes) } }
    }

    private func receiveServerRequest(_ data: Data) throws {
        let decoded: MCPServerRequest
        do { decoded = try JSONDecoder().decode(MCPServerRequest.self, from: data) }
        catch { throw MCPError.malformedMessage("Invalid MCP stdio server request") }
        if decoded.method == "ping", wireEra != .modern {
            try receiveServerPing(decoded)
            return
        }
        guard legacyInteractions else {
            throw MCPError.unavailable("Server requests over stdio are not supported. Refresh after updating the server or client.")
        }
        guard pending.count == 1, let (requestID, item) = pending.first,
              item.response == nil, let handler = item.interactionHandler,
              serverRequests.count + serverPings.count < 20 else {
            throw MCPError.capabilityUnavailable("Unscoped MCP stdio server request cannot be handled safely.")
        }
        let request = MCPServerRequest(jsonrpc: decoded.jsonrpc, id: decoded.id, method: decoded.method,
                                       params: decoded.params, scope: .inferredLegacyStdio)
        removeDeliveredServerPings()
        guard serverPings[request.id] == nil else { throw MCPError.malformedMessage("Duplicate MCP server request id") }
        if !item.writeComplete {
            try enqueueEarlyServerEvent(.request(data), requestID: requestID)
            return
        }
        guard serverRequests[request.id] == nil, serverPings[request.id] == nil else { throw MCPError.malformedMessage("Duplicate MCP server request id") }
        let token = UUID(), owner = item.owner, fence = MCPReplyFence(), handoffFence = MCPReplyFence()
        let authority = item.interactionAuthority.adding(item.interactionFence).adding(transportFence).adding(fence)
        let task = Task { [weak self] in
            defer { handoffFence.invalidate() }
            do {
                guard await self?.serverRequestIsCurrent(request.id, requestID: requestID, owner: owner, token: token) == true else { return }
                try Task.checkCancellation()
                try authority.commit {}
                let reply: MCPServerReply
                switch request.method {
                case "elicitation/create":
                    reply = try await handler(request.guardedForHandoff(authority.adding(handoffFence)))
                    handoffFence.invalidate()
                case "ping": reply = .result(.object([:]))
                default: reply = .error(.init(code: -32601, message: "Unsupported server request."))
                }
                try Task.checkCancellation()
                await self?.sendServerReply(reply, request: request, requestID: requestID, owner: owner, token: token, authority: authority)
            } catch {
                await self?.failServerRequest(request.id, requestID: requestID, owner: owner, token: token, error: error)
            }
        }
        serverRequests[request.id] = ServerInteraction(owner: owner, token: token, task: task, fence: fence)
    }

    private func receiveServerPing(_ request: MCPServerRequest) throws {
        removeDeliveredServerPings()
        guard !closed, let writer else { throw MCPError.cancelled }
        guard serverRequests[request.id] == nil else {
            throw MCPError.malformedMessage("Duplicate MCP server request id")
        }
        if var pending = serverPings[request.id] {
            // Once the prior reply has been handed to the pipe, the peer may
            // read it and reuse the ID before DispatchIO reports completion.
            // Hold at most one ambiguous reuse until that write succeeds.
            guard pending.receipt.hasHandedOff(), !pending.cancelled, pending.deferred == nil else {
                throw MCPError.malformedMessage("Duplicate MCP server request id")
            }
            pending.deferred = request
            serverPings[request.id] = pending
            return
        }
        guard serverRequests.count + serverPings.count < 20 else { throw MCPError.outputLimitExceeded }
        for item in pending.values {
            for event in item.earlyServerEvents {
                if case .request(let data) = event,
                   (try? JSONDecoder().decode(MCPServerRequest.self, from: data).id) == request.id {
                    throw MCPError.malformedMessage("Duplicate MCP server request id")
                }
            }
        }
        let token = UUID(), fence = MCPReplyFence(), deadline = MCPInteractionDeadline<Void>(), receipt = MCPStdioPingWriteReceipt()
        let encoded = try encodeLine(MCPServerResponse(id: request.id, reply: .result(.object([:]))))
        guard encoded.count <= Self.maximumMessageBytes else { throw MCPError.outputLimitExceeded }
        let line = encoded + Data([0x0A])
        let authority = MCPReplyAuthority().adding(transportFence).adding(fence)
        let task = Task { [weak self] in
            guard await self?.startServerPing(request.id, token: token) == true else { return }
            do {
                try await deadline.run(seconds: 10) {
                    try await writer.write(line, authority: authority, onHandoff: { receipt.markHandoff() },
                                           onCompletion: { receipt.complete($0) })
                }
                await self?.finishServerPing(request.id, token: token, error: nil)
            } catch {
                await self?.finishServerPing(request.id, token: token, error: error)
            }
        }
        serverPings[request.id] = ServerPing(token: token, task: task, fence: fence, receipt: receipt)
    }

    private func removeDeliveredServerPings() {
        serverPings = serverPings.filter { $0.value.deferred != nil || !$0.value.receipt.wasDelivered() }
    }

    private func startServerPing(_ id: MCPServerRequestID, token: UUID) -> Bool {
        guard var ping = serverPings[id], ping.token == token, !ping.cancelled, !closed else { return false }
        ping.started = true; serverPings[id] = ping
        return true
    }

    private func finishServerPing(_ id: MCPServerRequestID, token: UUID, error: (any Error)?) {
        guard let ping = serverPings[id], ping.token == token else { return }
        serverPings.removeValue(forKey: id)
        if let error, !ping.cancelled, !closed {
            terminate(error: (error as? MCPError) ?? .unavailable("MCP stdio ping reply failed."))
            return
        }
        if let deferred = ping.deferred, !closed {
            guard error == nil, !ping.cancelled else {
                terminate(error: .malformedMessage("Ambiguous cancelled MCP ping"))
                return
            }
            do { try receiveServerPing(deferred) }
            catch let error as MCPError { terminate(error: error) }
            catch { terminate(error: .malformedMessage("Invalid deferred MCP ping")) }
        }
    }

    private func serverRequestIsCurrent(_ id: MCPServerRequestID, requestID: Int, owner: UUID, token: UUID) -> Bool {
        guard let interaction = serverRequests[id], interaction.owner == owner, interaction.token == token,
              let item = pending[requestID], item.owner == owner, item.response == nil, !closed else { return false }
        return true
    }

    private func cancelServerRequest(_ data: Data) throws {
        let cancellation: MCPStdioServerCancellation
        do { cancellation = try JSONDecoder().decode(MCPStdioServerCancellation.self, from: data) }
        catch { throw MCPError.malformedMessage("Invalid MCP server cancellation") }
        if var ping = serverPings[cancellation.params.requestId] {
            ping.fence.invalidate()
            if ping.started { ping.cancelled = true; serverPings[cancellation.params.requestId] = ping }
            else { serverPings.removeValue(forKey: cancellation.params.requestId); ping.task.cancel() }
            return
        }
        guard legacyInteractions else { return }
        if pending.count == 1, let (requestID, item) = pending.first, !item.writeComplete {
            if item.response != nil { return }
            try enqueueEarlyServerEvent(.cancellation(data), requestID: requestID)
            return
        }
        let id = cancellation.params.requestId
        guard var interaction = serverRequests[id] else { return }
        interaction.fence.invalidate()
        if interaction.writing {
            interaction.cancelled = true
            serverRequests[id] = interaction
        } else {
            serverRequests.removeValue(forKey: id)
            interaction.task.cancel()
        }
    }

    private func enqueueEarlyServerEvent(_ event: EarlyServerEvent, requestID: Int) throws {
        guard var item = pending[requestID], item.response == nil,
              item.earlyServerEvents.count < 20,
              item.earlyServerEvents.reduce(event.size, { $0 + $1.size }) <= Self.maximumMessageBytes else {
            throw MCPError.outputLimitExceeded
        }
        item.earlyServerEvents.append(event)
        pending[requestID] = item
    }

    private func sendServerReply(_ reply: MCPServerReply, request: MCPServerRequest, requestID: Int,
                                 owner: UUID, token: UUID, authority: MCPReplyAuthority) async {
        guard var interaction = serverRequests[request.id], interaction.owner == owner, interaction.token == token,
              let item = pending[requestID], item.owner == owner, item.response == nil, let writer, !closed else { return }
        interaction.writing = true
        serverRequests[request.id] = interaction
        do {
            let line = try encodeLine(MCPServerResponse(id: request.id, reply: reply))
            guard line.count <= Self.maximumMessageBytes else { throw MCPError.outputLimitExceeded }
            try await writer.write(line + Data([0x0A]), authority: authority.combining(reply.authority))
            finishServerRequest(request.id, requestID: requestID, owner: owner, token: token)
        } catch {
            failServerRequest(request.id, requestID: requestID, owner: owner, token: token, error: error)
        }
    }

    private func finishServerRequest(_ id: MCPServerRequestID, requestID: Int, owner: UUID, token: UUID) {
        guard let interaction = serverRequests[id], interaction.owner == owner, interaction.token == token else { return }
        serverRequests.removeValue(forKey: id)
        finishPendingIfReady(requestID)
        if stdoutEOF { finishAfterStdoutEOF() }
    }

    private func failServerRequest(_ id: MCPServerRequestID, requestID: Int, owner: UUID, token: UUID, error: any Error) {
        guard let interaction = serverRequests[id], interaction.owner == owner, interaction.token == token else { return }
        serverRequests.removeValue(forKey: id)
        guard let item = pending[requestID], item.owner == owner else { return }
        if interaction.cancelled || item.response != nil {
            finishPendingIfReady(requestID)
            if stdoutEOF { finishAfterStdoutEOF() }
        } else {
            failRequest(requestID, owner: owner, error: (error as? MCPError) ?? .cancelled, terminate: true)
        }
    }

    private func cancelHandlingInteractions(owner: UUID) {
        let ids = serverRequests.filter { $0.value.owner == owner && !$0.value.writing }.map(\.key)
        for id in ids { serverRequests.removeValue(forKey: id)?.task.cancel() }
    }

    private func cancelInteractions(owner: UUID) {
        let ids = serverRequests.filter { $0.value.owner == owner }.map(\.key)
        for id in ids { serverRequests.removeValue(forKey: id)?.task.cancel() }
    }

    private func finishPendingIfReady(_ id: Int) {
        guard let item = pending[id], item.writeComplete, let response = item.response,
              !serverRequests.values.contains(where: { $0.owner == item.owner && $0.writing }) else { return }
        pending.removeValue(forKey: id)
        deliver(item, response: response)
    }

    private func finishWrite(_ id: Int, owner: UUID) {
        guard var item = pending[id], item.owner == owner else { return }
        item.writeTask = nil; item.writeComplete = true
        let early = item.earlyServerEvents
        item.earlyServerEvents.removeAll()
        pending[id] = item
        if item.response == nil {
            do {
                for event in early {
                    switch event {
                    case .request(let data): try receiveServerRequest(data)
                    case .cancellation(let data): try cancelServerRequest(data)
                    }
                }
            } catch let error as MCPError { terminate(error: error); return }
            catch { terminate(error: .malformedMessage("Invalid MCP stdio server interaction")); return }
        }
        finishPendingIfReady(id)
        if stdoutEOF { finishAfterStdoutEOF() }
    }

    private func deliver(_ item: Pending, response: MCPRPCResponse) {
        item.interactionFence.invalidate()
        cancelInteractions(owner: item.owner)
        item.timeout.cancel()
        // Complete the outer deadline before a following EOF can close the
        // connection and cancel the worker that is forwarding this result.
        requestDeadlines[item.owner]?.succeed(response)
        item.continuation.resume(returning: response)
    }

    private func cancelRequest(_ id: Int, owner: UUID) {
        guard let item = pending[id], item.owner == owner else { return }
        if item.writeComplete, item.response == nil, item.permitsCancellationNotification {
            let notification = MCPStdioCancellation(id: id)
            if let line = try? encodeLine(notification) { writer?.close(cancellation: line + Data([0x0A])) }
        }
        // A partial line cannot be followed by a cancellation message; close
        // the connection so no later message can complete or interleave it.
        failRequest(id, owner: owner, error: .cancelled, terminate: true)
    }

    private func failRequest(_ id: Int, owner: UUID, error: MCPError, terminate shouldTerminate: Bool) {
        guard let item = pending[id], item.owner == owner else { return }
        pending.removeValue(forKey: id)
        item.interactionFence.invalidate()
        cancelInteractions(owner: owner)
        item.writeTask?.cancel(); item.timeout.cancel(); item.continuation.resume(throwing: error)
        if shouldTerminate { terminate(error: error) }
    }

    private func timeoutRequest(_ id: Int, owner: UUID, isProbe: Bool) {
        guard let item = pending[id], item.owner == owner else { return }
        if isProbe && item.writeComplete && item.response == nil {
            retiredProbeIDs.insert(id)
            completedProbeTimeouts.insert(owner)
            failRequest(id, owner: owner, error: .timeout, terminate: false)
        } else {
            let error: MCPError = isProbe ? .unavailable("MCP discovery write did not complete.") : .timeout
            failRequest(id, owner: owner, error: error, terminate: true)
        }
    }

    private func processEnded(_ status: Int32) {
        guard process != nil, !closed else { return }
        exitStatus = status
        scheduleExitDrain()
        if stdoutEOF { finishAfterStdoutEOF() }
    }

    private func scheduleExitDrain() {
        guard exitDrain == nil else { return }
        exitDrain = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await self?.finishExitDrain()
        }
    }

    private func finishAfterStdoutEOF() {
        guard stdoutEOF, !closed else { return }
        // The output was read in order, but a final successful response may
        // still be waiting for its asynchronous input-write completion.
        guard !pending.values.contains(where: { item in
            item.response != nil && (!item.writeComplete || serverRequests.values.contains(where: { $0.owner == item.owner && $0.writing }))
        }) else { return }
        terminate(error: exitStatus.map(MCPError.processExited) ?? .unavailable("MCP server closed stdout."))
    }

    private func finishExitDrain() {
        guard !closed else { return }
        terminate(error: exitStatus.map(MCPError.processExited) ?? .unavailable("MCP server closed stdout."))
    }

    private func terminate(error: MCPError) {
        guard !closed else { return }
        transportFence.invalidate()
        subscriptionStart?.cancel(error: error); subscriptionStart = nil
        subscription?.ready.cancel(error: error); subscription = nil
        for entry in resourceSubscriptions.values { entry.ready.cancel(error: error); entry.startup.cancel(error: error) }
        resourceSubscriptions.removeAll(); retiredResourceSubscriptions.removeAll(); retiredResourceSubscriptionBytes = 0
        if probing, let process {
            switch error {
            case .processExited, .unavailable("MCP server closed stdout."):
                exitedProbeProcess = process
            default: break
            }
        }
        terminalError = error
        closed = true
        exitDrain?.cancel(); exitDrain = nil
        stdoutReader?.close(); stdoutReader = nil
        stderrReader?.close(); stderrReader = nil
        let items = pending.values; pending.removeAll()
        writer?.close(); writer = nil
        for item in items { item.interactionFence.invalidate(); item.writeTask?.cancel(); item.timeout.cancel(); item.continuation.resume(throwing: error) }
        let interactions = serverRequests.values; serverRequests.removeAll()
        for interaction in interactions { interaction.task.cancel() }
        let pings = serverPings.values; serverPings.removeAll()
        for ping in pings { ping.fence.invalidate(); ping.task.cancel() }
        let requests = requestDeadlines.values, notifications = notificationDeadlines.values
        requestDeadlines.removeAll(); notificationDeadlines.removeAll()
        for deadline in requests { deadline.cancel(error: error) }
        for deadline in notifications { deadline.cancel(error: error) }
        input?.closeFile(); input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil; stdout.removeAll()
    }
}
