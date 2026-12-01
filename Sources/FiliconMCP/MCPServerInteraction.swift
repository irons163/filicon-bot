import Foundation

public enum MCPServerRequestID: Codable, Hashable, Sendable {
    case string(String), integer(Int64)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .integer(try container.decode(Int64.self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self { case .string(let value): try container.encode(value); case .integer(let value): try container.encode(value) }
    }
}

public enum MCPServerRequestScope: Sendable, Equatable {
    case requestBound
    case inferredLegacyStdio
}

public struct MCPServerRequest: Decodable, Sendable {
    public let jsonrpc: String
    public let id: MCPServerRequestID
    public let method: String
    public let params: MCPJSONValue?
    public let scope: MCPServerRequestScope
    /// Present only when the transport can order an external handoff against
    /// this exact request's cancellation, completion and connection lifetime.
    /// A host must not start external navigation when this is absent.
    public let handoffAuthority: MCPReplyAuthority?
    /// True when the URL came from a completed URL_ELICITATION_REQUIRED
    /// response and accepting it will explicitly retry the original request.
    public let retriesOriginalRequest: Bool
    /// Optional, connection-scoped server completion indication. It never
    /// grants consent or causes the original request to be retried.
    public let completionWatch: MCPURLCompletionWatch?

    public init(jsonrpc: String, id: MCPServerRequestID, method: String, params: MCPJSONValue?,
                scope: MCPServerRequestScope = .requestBound) {
        self.jsonrpc = jsonrpc; self.id = id; self.method = method; self.params = params; self.scope = scope
        self.handoffAuthority = nil
        self.retriesOriginalRequest = false
        self.completionWatch = nil
    }

    private init(copy: MCPServerRequest, authority: MCPReplyAuthority?, retriesOriginalRequest: Bool, completionWatch: MCPURLCompletionWatch?) {
        jsonrpc = copy.jsonrpc; id = copy.id; method = copy.method; params = copy.params; scope = copy.scope
        handoffAuthority = authority
        self.retriesOriginalRequest = retriesOriginalRequest
        self.completionWatch = completionWatch
    }
    func guardedForHandoff(_ authority: MCPReplyAuthority, retriesOriginalRequest: Bool = false) -> MCPServerRequest {
        .init(copy: self, authority: handoffAuthority.map { $0.combining(authority) } ?? authority,
              retriesOriginalRequest: self.retriesOriginalRequest || retriesOriginalRequest, completionWatch: completionWatch)
    }
    func watchingCompletion(_ watch: MCPURLCompletionWatch?) -> MCPServerRequest {
        .init(copy: self, authority: handoffAuthority, retriesOriginalRequest: retriesOriginalRequest, completionWatch: watch)
    }

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try values.decode(String.self, forKey: .jsonrpc)
        id = try values.decode(MCPServerRequestID.self, forKey: .id)
        method = try values.decode(String.self, forKey: .method)
        params = try values.decodeIfPresent(MCPJSONValue.self, forKey: .params)
        scope = .requestBound
        handoffAuthority = nil
        retriesOriginalRequest = false
        completionWatch = nil
    }
}

private final class MCPReplyFenceOrdinals: @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt64 = 0
    func allocate() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        precondition(next < .max, "MCP reply fence identifiers exhausted")
        next += 1
        return next
    }
}

/// Invalidating this fence and starting an outgoing message are ordered by the same lock.
/// Once the operation starts, its external effects cannot be recalled.
public final class MCPReplyFence: @unchecked Sendable {
    private static let ordinals = MCPReplyFenceOrdinals()
    private let lock = NSLock()
    private var valid = true
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    fileprivate let ordinal: UInt64
    public init() { ordinal = Self.ordinals.allocate() }
    public func invalidate() {
        lock.lock(); valid = false
        let pending = Array(waiters.values); waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }
    public func waitForInvalidation() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if !valid || Task.isCancelled { lock.unlock(); continuation.resume(); return }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock(); let continuation = self.waiters.removeValue(forKey: id); self.lock.unlock()
            continuation?.resume()
        }
    }
    fileprivate func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw MCPError.cancelled }
        return try operation()
    }
}

public enum MCPContentListKind: Sendable, Equatable { case resources, prompts }

/// A single active, connection-scoped notification. Closing a watch wakes
/// waiters without reporting completion; unknown and repeated IDs are ignored.
public final class MCPURLCompletionWatch: @unchecked Sendable {
    private weak var feed: MCPContentChangeFeed?
    private let id: String
    private let signal = MCPReplyFence()
    private let lock = NSLock()
    private var complete = false
    private var closed = false
    fileprivate init(feed: MCPContentChangeFeed, id: String) { self.feed = feed; self.id = id }
    fileprivate func finish(completed: Bool) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true; complete = completed
        lock.unlock(); signal.invalidate()
    }
    public func waitForCompletion() async -> Bool {
        await signal.waitForInvalidation()
        guard !Task.isCancelled else { return false }
        return completed()
    }
    private func completed() -> Bool {
        lock.lock(); defer { lock.unlock() }; return complete
    }
    public func cancel() { feed?.removeURLCompletionWatch(id: id, watch: self); finish(completed: false) }
    deinit { cancel() }
}

/// A single consumer's interest in an exact URI. Releasing one consumer does
/// not revoke the other consumers watching the same resource.
public final class MCPResourceChangeWatch: @unchecked Sendable {
    public let fence: MCPReplyFence
    private weak var feed: MCPContentChangeFeed?
    private let uri: String
    private let id: UUID
    fileprivate init(feed: MCPContentChangeFeed, uri: String, id: UUID, fence: MCPReplyFence) {
        self.feed = feed; self.uri = uri; self.id = id; self.fence = fence
    }
    public func cancel() {
        feed?.removeResourceWatch(uri: uri, id: id)
        fence.invalidate()
    }
    deinit { cancel() }
}

/// A new fence is issued after each observed change. Invalidating the old
/// fence synchronously prevents a reviewed result from being published while
/// the UI is still waiting to process the notification.
public final class MCPContentChangeFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var resources = MCPReplyFence()
    private var prompts = MCPReplyFence()
    private var tools = MCPReplyFence()
    private var resourceWatches: [String: [UUID: MCPReplyFence]] = [:]
    private var watchCount = 0
    private var urlCompletionWatches: [String: MCPURLCompletionWatch] = [:]
    private var usedURLCompletionIDs = Set<String>()

    public init() {}
    func watchURLCompletion(id: String) -> MCPURLCompletionWatch? {
        lock.lock()
        if usedURLCompletionIDs.contains(id) {
            let ambiguous = urlCompletionWatches.removeValue(forKey: id)
            lock.unlock()
            ambiguous?.finish(completed: false)
            return nil
        }
        guard usedURLCompletionIDs.count < 1_024 else { lock.unlock(); return nil }
        usedURLCompletionIDs.insert(id)
        let watch = MCPURLCompletionWatch(feed: self, id: id)
        urlCompletionWatches[id] = watch
        lock.unlock()
        return watch
    }
    fileprivate func removeURLCompletionWatch(id: String, watch: MCPURLCompletionWatch) {
        lock.lock(); defer { lock.unlock() }
        if urlCompletionWatches[id] === watch { urlCompletionWatches.removeValue(forKey: id) }
    }
    func urlInteractionCompleted(id: String) {
        lock.lock(); defer { lock.unlock() }
        urlCompletionWatches.removeValue(forKey: id)?.finish(completed: true)
    }
    func toolCatalogFence() -> MCPReplyFence {
        lock.lock(); defer { lock.unlock() }; return tools
    }
    public func fence(for kind: MCPContentListKind) -> MCPReplyFence {
        lock.lock(); defer { lock.unlock() }
        return kind == .resources ? resources : prompts
    }
    public func changed(_ kind: MCPContentListKind) {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case .resources: resources.invalidate(); resources = MCPReplyFence()
        case .prompts: prompts.invalidate(); prompts = MCPReplyFence()
        }
    }
    /// A delivery gap can hide both list and individual-resource changes.
    /// Invalidate synchronously before any new observer can acquire a fence.
    func monitoringBoundaryChanged() {
        lock.lock(); defer { lock.unlock() }
        resources.invalidate(); resources = MCPReplyFence()
        prompts.invalidate(); prompts = MCPReplyFence()
        tools.invalidate(); tools = MCPReplyFence()
        for watches in resourceWatches.values {
            for fence in watches.values { fence.invalidate() }
        }
    }
    public func watchResource(uri: String) throws -> MCPResourceChangeWatch {
        try Self.validateResourceURI(uri)
        lock.lock(); defer { lock.unlock() }
        guard watchCount < 1_000 else { throw MCPError.outputLimitExceeded }
        let id = UUID(), fence = MCPReplyFence()
        resourceWatches[uri, default: [:]][id] = fence; watchCount += 1
        return MCPResourceChangeWatch(feed: self, uri: uri, id: id, fence: fence)
    }
    fileprivate func removeResourceWatch(uri: String, id: UUID) {
        lock.lock(); defer { lock.unlock() }
        if resourceWatches[uri]?.removeValue(forKey: id) != nil { watchCount -= 1 }
        if resourceWatches[uri]?.isEmpty == true { resourceWatches.removeValue(forKey: uri) }
    }
    public func resourceUpdated(uri: String) throws {
        try Self.validateResourceURI(uri)
        lock.lock(); defer { lock.unlock() }
        if let watches = resourceWatches[uri] {
            for fence in watches.values { fence.invalidate() }
        }
    }
    static func validateResourceURI(_ uri: String) throws {
        guard !uri.isEmpty, uri.utf8.count <= 8_192 else { throw MCPError.malformedMessage("Invalid resource update URI") }
    }
    func observeNotification(method: String, params: [String: Any]?) throws {
        if method == "notifications/elicitation/complete", let id = params?["elicitationId"] as? String {
            urlInteractionCompleted(id: id)
        }
        if method == "notifications/resources/list_changed" { changed(.resources) }
        if method == "notifications/prompts/list_changed" { changed(.prompts) }
        if method == "notifications/resources/updated" {
            guard let uri = params?["uri"] as? String else { throw MCPError.malformedMessage("Invalid resource update URI") }
            try resourceUpdated(uri: uri)
        }
    }
}

public struct MCPReplyAuthority: Sendable {
    private let fences: [MCPReplyFence]
    public init() { fences = [] }
    private init(fences: [MCPReplyFence]) { self.fences = fences }
    public func adding(_ fence: MCPReplyFence) -> MCPReplyAuthority {
        if fences.contains(where: { $0 === fence }) { return self }
        return .init(fences: (fences + [fence]).sorted { $0.ordinal < $1.ordinal })
    }
    public func combining(_ other: MCPReplyAuthority) -> MCPReplyAuthority {
        var combined = fences
        for fence in other.fences where !combined.contains(where: { $0 === fence }) { combined.append(fence) }
        return .init(fences: combined.sorted { $0.ordinal < $1.ordinal })
    }
    /// Returns when any constituent fence is invalidated or the caller is
    /// cancelled. An empty authority has no invalidation source.
    public func waitForInvalidation() async {
        guard !fences.isEmpty else {
            await MCPReplyFence().waitForInvalidation()
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for fence in fences { group.addTask { await fence.waitForInvalidation() } }
            _ = await group.next()
            group.cancelAll()
        }
    }
    /// Start the send synchronously while all fences are held. The operation must
    /// not wait for the send to complete or reenter or invalidate these fences.
    public func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        func acquire(_ index: Int) throws -> Value {
            if index == fences.count { return try operation() }
            return try fences[index].commit { try acquire(index + 1) }
        }
        return try acquire(0)
    }
}

public struct MCPServerReply: Sendable {
    public enum Payload: Sendable {
        case result(MCPJSONValue)
        case error(MCPRPCErrorObject)
    }
    public let payload: Payload
    public let authority: MCPReplyAuthority
    private init(payload: Payload, authority: MCPReplyAuthority = .init()) { self.payload = payload; self.authority = authority }
    public static func result(_ value: MCPJSONValue) -> MCPServerReply { .init(payload: .result(value)) }
    public static func error(_ value: MCPRPCErrorObject) -> MCPServerReply { .init(payload: .error(value)) }
    public func guarded(by fence: MCPReplyFence) -> MCPServerReply { .init(payload: payload, authority: authority.adding(fence)) }
}

public typealias MCPServerRequestHandler = @Sendable (MCPServerRequest) async throws -> MCPServerReply

final class MCPHTTPFormRequest: @unchecked Sendable {
    let request: MCPServerRequest
    let deadline = MCPInteractionDeadline<MCPServerReply>()
    let handoffFence = MCPReplyFence()
    init(_ request: MCPServerRequest) { self.request = request }
}

enum MCPServerInteractionEvent: Sendable {
    case request(MCPServerRequest, Data, MCPHTTPFormRequest?)
    case terminal([MCPHTTPFormRequest])
    case serverCancelled(MCPHTTPFormRequest)
}

/// Serializes the final-response boundary against a user's decision. A reply
/// chosen before completion may finish; an unanswered request is cancelled.
final class MCPHTTPInteractionLifecycle: @unchecked Sendable {
    private enum Phase { case waiting, chosen, cancelled }
    private struct Entry { let form: MCPHTTPFormRequest; var phase: Phase }
    private let lock = NSLock()
    private var seen = Set<MCPServerRequestID>()
    private var forms: [MCPServerRequestID: Entry] = [:]
    private var ended = false

    func register(_ request: MCPServerRequest, isPing: Bool) throws -> (MCPHTTPFormRequest?, Bool) {
        lock.lock(); defer { lock.unlock() }
        guard seen.count < 64, seen.insert(request.id).inserted else {
            throw MCPError.malformedMessage("Duplicate or excessive server requests")
        }
        guard !isPing else { return (nil, false) }
        let form = MCPHTTPFormRequest(request)
        if ended { form.handoffFence.invalidate() }
        forms[request.id] = Entry(form: form, phase: ended ? .cancelled : .waiting)
        return (form, ended)
    }

    func choose(_ form: MCPHTTPFormRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !ended, var entry = forms[form.request.id], entry.form === form, entry.phase == .waiting else { return false }
        entry.phase = .chosen; forms[form.request.id] = entry
        return true
    }

    func isCancelled(_ form: MCPHTTPFormRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = forms[form.request.id], entry.form === form else { return true }
        return entry.phase == .cancelled
    }

    func cancel(_ id: MCPServerRequestID) -> MCPHTTPFormRequest? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = forms[id], entry.phase == .waiting else { return nil }
        entry.phase = .cancelled; forms[id] = entry
        entry.form.handoffFence.invalidate()
        return entry.form
    }

    func finish() throws -> [MCPHTTPFormRequest] {
        lock.lock(); defer { lock.unlock() }
        guard !ended else { throw MCPError.malformedMessage("Multiple SSE responses") }
        ended = true
        var cancelled: [MCPHTTPFormRequest] = []
        for id in Array(forms.keys) {
            guard var entry = forms[id], entry.phase == .waiting else { continue }
            entry.phase = .cancelled; forms[id] = entry
            entry.form.handoffFence.invalidate()
            cancelled.append(entry.form)
        }
        return cancelled
    }

    func invalidateHandoffs() {
        lock.lock(); defer { lock.unlock() }
        for entry in forms.values { entry.form.handoffFence.invalidate() }
    }
}

struct MCPInteractiveHTTPResponse: Sendable {
    let response: MCPHTTPResponse
    let handled: [Data]
}

struct MCPServerResponse: Encodable {
    let jsonrpc = "2.0"
    let id: MCPServerRequestID
    let result: MCPJSONValue?
    let error: MCPRPCErrorObject?

    init(id: MCPServerRequestID, reply: MCPServerReply) {
        self.id = id
        switch reply.payload {
        case .result(let value): result = value; error = nil
        case .error(let value): result = nil; error = value
        }
    }
}

/// Resolves even if an injected interaction handler ignores task cancellation.
/// A late handler is cancelled and must check cancellation before sending.
final class MCPInteractionDeadline<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var work: Task<Void, Never>?
    private var timer: DispatchWorkItem?
    private var result: Result<Value, any Error>?

    func run(seconds: TimeInterval, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard seconds.isFinite, seconds > 0 else { throw MCPError.timeout }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result { lock.unlock(); continuation.resume(with: result); return }
                self.continuation = continuation
                let work = Task {
                    do { self.finish(.success(try await operation()), cancelWork: false) }
                    catch { self.finish(.failure(error), cancelWork: false) }
                }
                self.work = work
                let timer = DispatchWorkItem { self.finish(.failure(MCPError.timeout), cancelWork: true) }
                self.timer = timer
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + min(seconds, 31_536_000), execute: timer)
            }
        } onCancel: { self.finish(.failure(CancellationError()), cancelWork: true) }
    }

    func cancel(error: MCPError = .cancelled) { finish(.failure(error), cancelWork: true) }
    func succeed(_ value: Value) { finish(.success(value), cancelWork: false) }
    func succeedCancellingWork(_ value: Value) { finish(.success(value), cancelWork: true) }

    private func finish(_ result: Result<Value, any Error>, cancelWork: Bool) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation, work = self.work, timer = self.timer
        self.continuation = nil; self.work = nil; self.timer = nil
        lock.unlock()
        timer?.cancel()
        if cancelWork { work?.cancel() }
        continuation?.resume(with: result)
    }
}

final class MCPInteractionFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?
    func set(_ error: any Error) { lock.lock(); if self.error == nil { self.error = error }; lock.unlock() }
    func get() -> (any Error)? { lock.lock(); defer { lock.unlock() }; return error }
}
