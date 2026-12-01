import Foundation

/// A task handle is a bearer capability. It must stay bound to the original
/// connection and must never be included in an error, diagnostic, or log.
struct MCPTaskSnapshot: Sendable {
    enum State: Sendable {
        case working
        case inputRequired([String: MCPJSONValue])
        case completed(MCPJSONValue)
        case failed(code: Int, message: String)
        case cancelled
    }

    let id: String
    let pollMilliseconds: Int64
    let state: State

    init(_ value: MCPJSONValue, expectedID: String? = nil, isCreation: Bool = false) throws {
        guard let object = value.objectValue,
              let id = object["taskId"]?.stringValue, !id.isEmpty, id.utf8.count <= 4_096,
              expectedID.map({ $0.utf8.elementsEqual(id.utf8) }) ?? true,
              let status = object["status"]?.stringValue,
              let created = object["createdAt"]?.stringValue,
              let updated = object["lastUpdatedAt"]?.stringValue,
              Self.validTimestamp(created), Self.validTimestamp(updated),
              object["ttlMs"] != nil,
              object["ttlMs"] == .null || Self.validMilliseconds(object["ttlMs"]),
              object["statusMessage"] == nil || object["statusMessage"]?.stringValue != nil else {
            throw MCPError.malformedMessage("Invalid MCP task metadata")
        }
        if isCreation {
            guard object["resultType"] == .string("task") else { throw MCPError.malformedMessage("Invalid task creation result") }
        } else if let resultType = object["resultType"], resultType != .string("complete") {
            throw MCPError.malformedMessage("Invalid task status result")
        }
        let interval: Int64
        if let raw = object["pollIntervalMs"] {
            guard Self.validMilliseconds(raw), case .number(let n) = raw else { throw MCPError.malformedMessage("Invalid task polling interval") }
            // Clamp only upward: a zero interval must not create a busy loop.
            interval = max(250, Int64(n))
        } else { interval = 1_000 }
        let parsed: State
        switch status {
        case "working": parsed = .working
        case "input_required":
            if isCreation && object["inputRequests"] == nil { parsed = .inputRequired([:]); break }
            guard let requests = object["inputRequests"]?.objectValue, requests.count <= 16 else {
                throw MCPError.malformedMessage("Invalid task input requests")
            }
            parsed = .inputRequired(requests)
        case "completed":
            if isCreation && object["result"] == nil { parsed = .working; break }
            guard let result = object["result"], result.objectValue != nil else { throw MCPError.malformedMessage("Invalid task result") }
            parsed = .completed(result)
        case "failed":
            if isCreation && object["error"] == nil { parsed = .working; break }
            guard let error = object["error"]?.objectValue, case .number(let number) = error["code"],
                  number.isFinite, number.rounded(.towardZero) == number, abs(number) <= 9_007_199_254_740_991,
                  let message = error["message"]?.stringValue else { throw MCPError.malformedMessage("Invalid task error") }
            parsed = .failed(code: Int(number), message: String(message.replacingOccurrences(of: id, with: "[task]").prefix(2_000)))
        case "cancelled": parsed = .cancelled
        default: throw MCPError.malformedMessage("Unknown task status")
        }
        self.id = id
        self.pollMilliseconds = interval
        self.state = parsed
    }

    private static func validMilliseconds(_ value: MCPJSONValue?) -> Bool {
        guard case .number(let number) = value else { return false }
        return number.isFinite && number >= 0 && number <= 9_007_199_254_740_991 && number.rounded(.towardZero) == number
    }

    private static func validTimestamp(_ value: String) -> Bool {
        guard value.utf8.count <= 64 else { return false }
        let formatter = ISO8601DateFormatter()
        if formatter.date(from: value) != nil { return true }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) != nil
    }
}

/// Registers at most one cooperative cancellation, including the race where
/// cancellation arrives while the task-creation response is being delivered.
final class MCPTaskCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private let send: @Sendable (String) async -> Void
    private var id: String?
    private var cancelled = false
    private var sent = false
    private var finished = false
    private var mayHaveStarted = false
    private var pendingCancellation: Task<Void, Never>?

    init(send: @escaping @Sendable (String) async -> Void) { self.send = send }

    func register(_ value: String) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        id = value
        let shouldSend = cancelled && !sent
        if shouldSend {
            sent = true
            let send = self.send
            pendingCancellation = Task.detached { await send(value) }
        }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let value = !finished && !sent ? id : nil
        if let value {
            sent = true
            let send = self.send
            pendingCancellation = Task.detached { await send(value) }
        }
        lock.unlock()
    }

    func finish() {
        lock.lock(); finished = true; id = nil; lock.unlock()
    }

    /// Conservative: the request is about to be handed off and may already
    /// reach the server even if cancellation races with transport startup.
    func markRequestMayHaveStarted() {
        lock.lock(); mayHaveStarted = true; lock.unlock()
    }

    /// A non-task request has received its response. If it asks for input,
    /// cancellation while waiting for the human must not be confused with
    /// loss of the in-flight request; a later retry marks the boundary anew.
    func markRequestResponseReceived() {
        lock.lock(); mayHaveStarted = false; lock.unlock()
    }

    var isOutstanding: Bool {
        lock.lock(); defer { lock.unlock() }
        return id != nil && !finished
    }

    var outcomeMayBeUnknown: Bool {
        lock.lock(); defer { lock.unlock() }
        return mayHaveStarted && !finished
    }

    func cancellationTask() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return pendingCancellation
    }
}
