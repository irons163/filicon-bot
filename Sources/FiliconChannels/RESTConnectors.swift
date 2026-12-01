import CryptoKit
import Foundation

public typealias ChannelSecretResolver = @Sendable (String) async throws -> String
public typealias ChannelBlobReader = @Sendable (ChannelAttachment) async throws -> Data
public typealias ChannelBlobIngestor = @Sendable (Data, String, String) async throws -> ChannelAttachment
public typealias ChannelSleep = @Sendable (Duration) async throws -> Void

private final class ChannelNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum RESTChannelConnectorError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String), invalidResponse, remote(String), attachmentsRequireUpload
    case unsafeRemoteURL, attachmentTooLarge(String), unsupportedAttachmentType(String), attachmentIntegrity
    case consumerTooSlow
    case temporarilyUnavailable(Int)
    case responseTooLarge(limit: Int)
    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let v), .remote(let v): v
        case .invalidResponse: "The channel service returned an invalid response."
        case .attachmentsRequireUpload: "This connector needs a content-addressed blob resolver to transfer attachments."
        case .unsafeRemoteURL: "The channel service returned an untrusted URL or redirect."
        case .attachmentTooLarge(let v): "Attachment \(v) exceeds the 25 MB channel limit."
        case .unsupportedAttachmentType(let v): "Attachment type \(v) is not allowed."
        case .attachmentIntegrity: "Attachment bytes failed their SHA-256 integrity check."
        case .consumerTooSlow: "The channel event consumer fell behind; resume from the last saved cursor."
        case .temporarilyUnavailable(let status): "The channel service is temporarily unavailable (HTTP \(status))."
        case .responseTooLarge(let limit): "The channel response exceeds \(limit) bytes."
        }
    }
}

enum ChannelAttachmentPolicy {
    static let maximumBytes: Int64 = 25 * 1_024 * 1_024
    static func validate(filename: String, mimeType: String, count: Int64) throws {
        guard count >= 0, count <= maximumBytes else { throw RESTChannelConnectorError.attachmentTooLarge(filename) }
        guard !filename.isEmpty, filename != ".", filename != "..", filename.utf8.count <= 255,
              !filename.contains("/"), !filename.contains("\\"),
              !filename.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw RESTChannelConnectorError.attachmentIntegrity
        }
        let normalized = mimeType.lowercased()
        let safeSyntax = normalized.utf8.count <= 128
            && normalized.range(of: "^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$", options: .regularExpression) != nil
        let ok = safeSyntax && (normalized.hasPrefix("image/") || normalized.hasPrefix("audio/") || normalized.hasPrefix("video/") || normalized.hasPrefix("text/") || ["application/pdf", "application/json", "application/zip", "application/octet-stream"].contains(normalized))
        guard ok else { throw RESTChannelConnectorError.unsupportedAttachmentType(mimeType) }
    }
    static func verify(_ attachment: ChannelAttachment, _ data: Data) throws {
        try validate(filename: attachment.filename, mimeType: attachment.mimeType, count: Int64(data.count))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard attachment.byteCount == Int64(data.count), attachment.blobID == digest else { throw RESTChannelConnectorError.attachmentIntegrity }
    }
    static func detectedMIMEType(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(16))
        if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "image/png" }
        if bytes.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        if bytes.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if bytes.count >= 12, bytes.prefix(4).elementsEqual("RIFF".utf8),
           bytes[8..<12].elementsEqual("WEBP".utf8) { return "image/webp" }
        if bytes.starts(with: Array("%PDF-".utf8)) { return "application/pdf" }
        if bytes.starts(with: [0x50, 0x4b, 0x03, 0x04]) { return "application/zip" }
        if let string = String(data: data.prefix(4_096), encoding: .utf8) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.first == "{" || trimmed.first == "[" { return "application/json" }
            if !trimmed.isEmpty { return "text/plain" }
        }
        return "application/octet-stream"
    }
}

private struct ChannelHTTP: Sendable {
    static let maximumAPIBytes = 16 * 1_024 * 1_024
    let session: URLSession
    let sleep: ChannelSleep
    func data(_ request: URLRequest, origins: Set<String>, maximumBytes: Int = Self.maximumAPIBytes) async throws -> (Data, HTTPURLResponse) {
        guard maximumBytes >= 0, let original = request.url, original.scheme == "https",
              original.user == nil, original.password == nil, origins.contains(Self.origin(original)) else {
            throw RESTChannelConnectorError.unsafeRemoteURL
        }
        var retries = 0
        while true {
            let (data, http) = try await boundedResponse(request, origins: origins, maximumBytes: maximumBytes)
            if http.statusCode == 429, retries < 3 {
                retries += 1
                let jsonDelay = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["retry_after"] as? Double
                let delay = max(0, min(120, Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? jsonDelay ?? 1))
                try await sleep(.milliseconds(Int64(delay * 1_000))); continue
            }
            return (data, http)
        }
    }

    private func boundedResponse(_ request: URLRequest, origins: Set<String>, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let (stream, response) = try await session.bytes(for: request, delegate: ChannelNoRedirectDelegate())
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, let final = http.url, final.scheme == "https",
              final.user == nil, final.password == nil, origins.contains(Self.origin(final)),
              request.url.map({ Self.origin($0) == Self.origin(final) }) == true else { throw RESTChannelConnectorError.unsafeRemoteURL }
        // An error response has its own small budget; it need not fit a
        // successful attachment's declared size (which may be zero).
        let responseLimit = (200..<300).contains(http.statusCode) ? maximumBytes : min(Self.maximumAPIBytes, max(maximumBytes, 64 * 1_024))
        guard response.expectedContentLength <= Int64(responseLimit) else { throw RESTChannelConnectorError.responseTooLarge(limit: responseLimit) }
        var data = Data()
        data.reserveCapacity(min(responseLimit, 64 * 1_024))
        for try await byte in stream {
            try Task.checkCancellation()
            guard data.count < responseLimit else { throw RESTChannelConnectorError.responseTooLarge(limit: responseLimit) }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, http)
    }
    static func origin(_ url: URL) -> String { "\(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")" }
}

enum ChannelCursorValidation {
    static func isValid(_ value: String, platform: String) -> Bool {
        switch platform {
        case "slack":
            return value.utf8.count <= 64 && value.range(of: #"^[0-9]+\.[0-9]{6}$"#, options: .regularExpression) != nil
                && Double(value).map(\.isFinite) == true
        case "discord":
            return !value.isEmpty && value.utf8.count <= 20 && value.utf8.allSatisfy { (48...57).contains($0) }
        default: return false
        }
    }
}

struct ChannelBacklogMessage {
    let id: String
    let payload: [String: Any]
    let weight: Int
}

/// Cache a bounded scan when possible; if it exceeds the budget, retain only
/// the oldest batch and rescan from its committed cursor on the next round.
struct ChannelBacklogCollector {
    static let maximumBytes = 8 * 1_024 * 1_024
    static let maximumRecords = 10_000
    static let batchSize = 100
    private let byteBudget: Int
    private let recordBudget: Int
    private var all: [ChannelBacklogMessage]? = []
    private var ids = Set<String>()
    private var bytes = 0
    private var oldest: [ChannelBacklogMessage] = []

    init(byteBudget: Int, recordBudget: Int) {
        self.byteBudget = max(0, byteBudget); self.recordBudget = max(0, recordBudget)
    }

    mutating func offer(id: String, payload: [String: Any]) throws {
        if all != nil, ids.contains(id) { return }
        let weight = try all == nil ? 0 : JSONSerialization.data(withJSONObject: payload).count + 512
        let item = ChannelBacklogMessage(id: id, payload: payload, weight: weight)
        if all != nil {
            if ids.count < recordBudget, weight <= byteBudget - bytes {
                all?.append(item); ids.insert(id); bytes += weight
                return
            }
            oldest = Array((all ?? []).sorted(by: Self.less).prefix(Self.batchSize))
            all = nil; ids.removeAll(keepingCapacity: false); bytes = 0
        }
        guard !oldest.contains(where: { $0.id == id }) else { return }
        oldest.append(item); oldest.sort(by: Self.less)
        if oldest.count > Self.batchSize { oldest.removeLast() }
    }

    func batches() -> (first: [ChannelBacklogMessage], rest: [ChannelBacklogMessage]) {
        guard let all else { return (oldest, []) }
        let sorted = all.sorted(by: Self.less)
        return (Array(sorted.prefix(Self.batchSize)), Array(sorted.dropFirst(Self.batchSize)))
    }

    private static func less(_ lhs: ChannelBacklogMessage, _ rhs: ChannelBacklogMessage) -> Bool {
        lhs.id.compare(rhs.id, options: .numeric) == .orderedAscending
    }
}

private struct ChannelBacklogWindow {
    let messages: [ChannelBacklogMessage]
    let expires: ContinuousClock.Instant
    let bytes: Int
    var offset = 0
}

struct ChannelBacklogWindows {
    private var values: [String: ChannelBacklogWindow] = [:]
    private var bytes = 0
    private var records = 0
    private let now: @Sendable () -> ContinuousClock.Instant

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) { self.now = now }

    var remainingBytes: Int { max(0, ChannelBacklogCollector.maximumBytes - bytes) }
    var remainingRecords: Int { max(0, ChannelBacklogCollector.maximumRecords - records) }

    mutating func next(channel: String) -> [ChannelBacklogMessage]? {
        guard var value = values[channel] else { return nil }
        guard now() < value.expires else { remove(channel); return nil }
        let end = min(value.offset + ChannelBacklogCollector.batchSize, value.messages.count)
        let batch = Array(value.messages[value.offset..<end])
        value.offset = end
        if end == value.messages.count { remove(channel) } else { values[channel] = value }
        return batch
    }

    mutating func retain(_ messages: [ChannelBacklogMessage], channel: String, expires: ContinuousClock.Instant) {
        guard !messages.isEmpty, now() < expires else { return }
        let weight = messages.reduce(0) { $0 + $1.weight }
        guard weight <= remainingBytes, messages.count <= remainingRecords else { return }
        values[channel] = .init(messages: messages, expires: expires, bytes: weight)
        bytes += weight; records += messages.count
    }

    private mutating func remove(_ channel: String) {
        guard let previous = values.removeValue(forKey: channel) else { return }
        bytes -= previous.bytes; records -= previous.messages.count
    }
}

public struct SlackChannelConnector: ChannelBackpressuredConnector {
    public let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Slack", supportsThreads: true, supportsAttachments: true)
    private let http: ChannelHTTP; private let resolveSecret: ChannelSecretResolver
    private let readBlob: ChannelBlobReader?; private let ingestBlob: ChannelBlobIngestor?; private let pollingInterval: Duration
    private static let apiOrigins: Set<String> = ["https://slack.com"]
    private static let fileOrigins: Set<String> = ["https://files.slack.com", "https://files.slack-edge.com"]
    public init(session: URLSession = .shared, pollingInterval: Duration = .seconds(3), resolveSecret: @escaping ChannelSecretResolver,
                readBlob: ChannelBlobReader? = nil, ingestBlob: ChannelBlobIngestor? = nil,
                sleep: @escaping ChannelSleep = { try await Task.sleep(for: $0) }) {
        http = .init(session: session, sleep: sleep); self.pollingInterval = pollingInterval; self.resolveSecret = resolveSecret; self.readBlob = readBlob; self.ingestBlob = ingestBlob
    }
    public func profile(connection: ChannelConnection) async throws -> ChannelProfile? {
        let token = try await resolveSecret(connection.secretReference)
        return try await profile(token: token)
    }
    private func profile(token: String) async throws -> ChannelProfile? {
        let j = try await api("auth.test", token: token)
        guard let id = j["user_id"] as? String else { return nil }
        return .init(id: id, displayName: j["user"] as? String ?? "Slack bot", workspaceID: j["team_id"] as? String)
    }

    func conversationID(named input: String, connection: ChannelConnection) async throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String(value.dropFirst())
        guard value.hasPrefix("#"), (1...80).contains(name.count), name.utf8.count <= 320,
              !name.contains("#"), name.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { throw SlackConversationLookupError.invalidName }

        let token = try await resolveSecret(connection.secretReference)
        try Task.checkCancellation()
        guard let workspace = try await profile(token: token)?.workspaceID, workspace.utf8.count <= 128,
              workspace.range(of: "^T[A-Z0-9]+\\z", options: .regularExpression) != nil,
              (connection.profile?.workspaceID ?? connection.accountID).map({ $0 == workspace }) ?? true
        else { throw SlackConversationLookupError.workspaceChanged }

        let filters: [URLQueryItem] = [
            .init(name: "team_id", value: workspace),
            .init(name: "types", value: "public_channel,private_channel"),
            .init(name: "exclude_archived", value: "true"),
            .init(name: "limit", value: "200")
        ]
        var matchingID: String?
        var cursor: String?
        var seenCursors = Set<String>()
        for _ in 0..<20 {
            try Task.checkCancellation()
            let query = filters + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            let page: [String: Any]
            do { page = try await get("conversations.list", query: query, token: token) }
            catch RESTChannelConnectorError.remote("missing_scope") { throw SlackConversationLookupError.missingScope }
            guard let channels = page["channels"] as? [[String: Any]] else {
                throw RESTChannelConnectorError.invalidResponse
            }
            for channel in channels {
                guard channel["name"] as? String == name, channel["is_archived"] as? Bool != true else { continue }
                guard let id = channel["id"] as? String, id.utf8.count <= 128,
                      id.range(of: "^[CG][A-Z0-9]+\\z", options: .regularExpression) != nil
                else { throw RESTChannelConnectorError.invalidResponse }
                if let matchingID, matchingID != id { throw SlackConversationLookupError.ambiguous }
                matchingID = id
            }
            let metadata = page["response_metadata"] as? [String: Any]
            if page["response_metadata"] != nil, metadata == nil, !(page["response_metadata"] is NSNull) {
                throw RESTChannelConnectorError.invalidResponse
            }
            let next = metadata?["next_cursor"]
            if let next, !(next is String), !(next is NSNull) { throw RESTChannelConnectorError.invalidResponse }
            guard let next = next as? String, !next.isEmpty else {
                guard let matchingID else { throw SlackConversationLookupError.notFound }
                return matchingID
            }
            guard next.utf8.count <= 4_096, seenCursors.insert(next).inserted else {
                throw RESTChannelConnectorError.invalidResponse
            }
            cursor = next
        }
        throw SlackConversationLookupError.tooManyPages
    }

    public func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        ChannelDemandStream { receive in try await consumeInbound(connection: connection, receive: receive) }.stream()
    }

    public func consumeInbound(connection: ChannelConnection,
                               receive: @escaping @Sendable (ChannelEnvelope) async throws -> Void) async throws {
                    let token = try await resolveSecret(connection.secretReference), own = try await profile(token: token)
                    let channels = Self.channelIDs(connection.accountLabel)
                    guard !channels.isEmpty else { throw RESTChannelConnectorError.invalidConfiguration("Enter one or more Slack channel IDs.") }
                    if connection.channelCursors == nil, let legacy = connection.cursor,
                       !ChannelCursorValidation.isValid(legacy, platform: "slack") { throw RESTChannelConnectorError.invalidResponse }
                    var cursors = connection.channelCursors ?? Dictionary(uniqueKeysWithValues: Set(channels).compactMap { channel in
                        connection.cursor.map { (channel, $0) }
                    })
                    var windows = ChannelBacklogWindows()
                    while !Task.isCancelled {
                        var hasMoreWork = false
                        for channel in channels {
                            let selected: [ChannelBacklogMessage]
                            if let cached = windows.next(channel: channel) { selected = cached }
                            else {
                            let baseline = cursors[channel], expires = ContinuousClock.now.advanced(by: .seconds(60))
                            var next: String?, latest: String?, pages = 0
                            var seenCursors = Set<String>(), cursorBytes = 0
                            var collector = ChannelBacklogCollector(byteBudget: windows.remainingBytes, recordBudget: windows.remainingRecords)
                            repeat {
                                try Task.checkCancellation()
                                pages += 1
                                guard pages <= 10_000 else { throw RESTChannelConnectorError.invalidResponse }
                                var q: [URLQueryItem] = [.init(name: "channel", value: channel), .init(name: "limit", value: "100")]
                                if let baseline { q.append(.init(name: "oldest", value: baseline)) }
                                if let latest { q.append(.init(name: "latest", value: latest)) }
                                if let next { q.append(.init(name: "cursor", value: next)) }
                                let j = try await get("conversations.history", query: q, token: token)
                                guard let messages = j["messages"] as? [[String: Any]] else { throw RESTChannelConnectorError.invalidResponse }
                                var oldestOnPage: String?
                                for m in messages {
                                    guard let ts = m["ts"] as? String, ChannelCursorValidation.isValid(ts, platform: "slack") else { throw RESTChannelConnectorError.invalidResponse }
                                    if oldestOnPage == nil || ts.compare(oldestOnPage!, options: .numeric) == .orderedAscending { oldestOnPage = ts }
                                    guard baseline.map({ ts.compare($0, options: .numeric) == .orderedDescending }) ?? true else { continue }
                                    guard m["user"] as? String != own?.id, m["bot_id"] == nil, m["subtype"] as? String != "bot_message" else { continue }
                                    try collector.offer(id: ts, payload: m)
                                }
                                let candidate = ((j["response_metadata"] as? [String: Any])?["next_cursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                if let candidate {
                                    let size = candidate.utf8.count
                                    guard size <= 4_096, size <= 2 * 1_024 * 1_024 - cursorBytes,
                                          seenCursors.insert("cursor:\(candidate)").inserted else { throw RESTChannelConnectorError.invalidResponse }
                                    cursorBytes += size
                                    next = candidate
                                } else if j["has_more"] as? Bool == true {
                                    guard let oldestOnPage, oldestOnPage.utf8.count <= 2 * 1_024 * 1_024 - cursorBytes,
                                          seenCursors.insert("latest:\(oldestOnPage)").inserted else { throw RESTChannelConnectorError.invalidResponse }
                                    cursorBytes += oldestOnPage.utf8.count
                                    latest = oldestOnPage; next = nil
                                } else { next = nil; break }
                            } while !Task.isCancelled
                            let batches = collector.batches()
                            selected = batches.first
                            windows.retain(batches.rest, channel: channel, expires: expires)
                            }
                            hasMoreWork = hasMoreWork || selected.count == 100
                            for item in selected {
                                try Task.checkCancellation()
                                let files = try await download(item.payload["files"] as? [[String: Any]] ?? [], token: token)
                                try await receive(Self.envelope(item.payload, ts: item.id, channel: channel, connection: connection, attachments: files))
                                cursors[channel] = item.id
                            }
                        }
                        if !hasMoreWork { try await Task.sleep(for: pollingInterval) }
                    }
    }
    public func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        let token = try await resolveSecret(connection.secretReference)
        if message.attachments.isEmpty {
            var p: [String: Any] = ["channel": address.channelID, "text": message.text, "client_msg_id": idempotencyKey.uuidString]; if let t = address.threadID { p["thread_ts"] = t }
            _ = try await api("chat.postMessage", token: token, payload: p); return
        }
        guard let readBlob else { throw RESTChannelConnectorError.attachmentsRequireUpload }
        var completed: [[String: String]] = []
        for a in message.attachments {
            let bytes = try await readBlob(a); try ChannelAttachmentPolicy.verify(a, bytes)
            let grant = try await api("files.getUploadURLExternal", token: token, payload: ["filename": a.filename, "length": a.byteCount])
            guard let url = (grant["upload_url"] as? String).flatMap(URL.init(string:)), let id = grant["file_id"] as? String, Self.fileOrigins.contains(ChannelHTTP.origin(url)) else { throw RESTChannelConnectorError.unsafeRemoteURL }
            var r = URLRequest(url: url, timeoutInterval: 60); r.httpMethod = "POST"; r.httpBody = bytes; r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (_, response) = try await http.data(r, origins: Self.fileOrigins); guard (200..<300).contains(response.statusCode) else { throw RESTChannelConnectorError.remote("Slack upload failed") }
            completed.append(["id": id, "title": a.filename])
        }
        var p: [String: Any] = ["files": completed, "channel_id": address.channelID, "initial_comment": message.text]; if let t = address.threadID { p["thread_ts"] = t }
        _ = try await api("files.completeUploadExternal", token: token, payload: p)
    }
    public func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        let token = try await resolveSecret(connection.secretReference)
        _ = try await api("reactions.add", token: token, payload: ["channel": address.channelID, "timestamp": eventID, "name": emoji])
    }
    public func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        let token = try await resolveSecret(connection.secretReference)
        _ = try await api("reactions.remove", token: token, payload: ["channel": address.channelID, "timestamp": eventID, "name": emoji])
    }
    private func api(_ method: String, token: String, payload: [String: Any]? = nil) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!, timeoutInterval: 30); r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let payload { r.httpMethod = "POST"; r.httpBody = try JSONSerialization.data(withJSONObject: payload); r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (d, h) = try await http.data(r, origins: Self.apiOrigins)
        if h.statusCode == 429 || (500..<600).contains(h.statusCode) { throw RESTChannelConnectorError.temporarilyUnavailable(h.statusCode) }
        guard (200..<300).contains(h.statusCode), let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw RESTChannelConnectorError.invalidResponse }
        guard j["ok"] as? Bool == true else { let e = j["error"] as? String ?? "Slack request failed"; if ["invalid_auth", "token_expired", "account_inactive"].contains(e) { throw ChannelServiceError.authExpired(e) }; throw RESTChannelConnectorError.remote(e) }; return j
    }
    private func get(_ path: String, query: [URLQueryItem], token: String) async throws -> [String: Any] {
        var components = URLComponents(string: "https://slack.com/api/\(path)")!
        components.queryItems = query
        // Slack's form decoder otherwise interprets literal plus signs in cursors as spaces.
        if let encoded = components.percentEncodedQuery {
            components.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (d, h) = try await http.data(request, origins: Self.apiOrigins)
        if h.statusCode == 429 || (500..<600).contains(h.statusCode) { throw RESTChannelConnectorError.temporarilyUnavailable(h.statusCode) }
        guard (200..<300).contains(h.statusCode), let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw RESTChannelConnectorError.invalidResponse }
        guard j["ok"] as? Bool == true else {
            let error = j["error"] as? String ?? "Slack request failed"
            if ["invalid_auth", "token_expired", "account_inactive"].contains(error) { throw ChannelServiceError.authExpired(error) }
            throw RESTChannelConnectorError.remote(error)
        }
        return j
    }
    private func download(_ files: [[String: Any]], token: String) async throws -> [ChannelAttachment] {
        guard !files.isEmpty else { return [] }; guard let ingestBlob else { throw RESTChannelConnectorError.attachmentsRequireUpload }; var out: [ChannelAttachment] = []
        for f in files {
            let n = f["name"] as? String ?? "Slack file", count = Int64(f["size"] as? Int ?? 0)
            guard count >= 0, count <= ChannelAttachmentPolicy.maximumBytes else { throw RESTChannelConnectorError.attachmentTooLarge(n) }
            guard let u = ((f["url_private_download"] ?? f["url_private"]) as? String).flatMap(URL.init(string:)), Self.fileOrigins.contains(ChannelHTTP.origin(u)) else { throw RESTChannelConnectorError.unsafeRemoteURL }
            var r = URLRequest(url: u); r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization"); let (d, h) = try await http.data(r, origins: Self.fileOrigins, maximumBytes: Int(count))
            if h.statusCode == 429 || (500..<600).contains(h.statusCode) { throw RESTChannelConnectorError.temporarilyUnavailable(h.statusCode) }
            guard (200..<300).contains(h.statusCode), Int64(d.count) == count else { throw RESTChannelConnectorError.attachmentIntegrity }
            let detected = ChannelAttachmentPolicy.detectedMIMEType(d); try ChannelAttachmentPolicy.validate(filename: n, mimeType: detected, count: Int64(d.count))
            let a = try await ingestBlob(d, n, detected); try ChannelAttachmentPolicy.verify(a, d); out.append(a)
        }; return out
    }
    private static func envelope(_ m: [String: Any], ts: String, channel: String, connection: ChannelConnection, attachments: [ChannelAttachment]) -> ChannelEnvelope {
        let rs = (m["reactions"] as? [[String: Any]] ?? []).compactMap { x -> ChannelReaction? in guard let n = x["name"] as? String else { return nil }; return .init(emoji: n, count: x["count"] as? Int ?? 0, actorIDs: x["users"] as? [String] ?? []) }
        return .init(connectionID: connection.id, externalEventID: ts, address: .init(platform: "slack", channelID: channel, threadID: m["thread_ts"] as? String), senderID: m["user"] as? String ?? "slack", senderDisplayName: m["username"] as? String ?? m["user"] as? String ?? "Slack", text: m["text"] as? String ?? "", timestamp: Date(timeIntervalSince1970: Double(ts) ?? Date().timeIntervalSince1970), cursor: ts, attachments: attachments, reactions: rs, channelScopedIdentity: true)
    }
    static func channelIDs(_ v: String) -> [String] {
        var seen = Set<String>()
        return v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private static func newer(_ c: String, _ current: String?) -> String { current.map { c.compare($0, options: .numeric) == .orderedDescending ? c : $0 } ?? c }
}

public struct DiscordChannelConnector: ChannelBackpressuredConnector {
    public let descriptor = ChannelConnectorDescriptor(id: "discord", displayName: "Discord", supportsThreads: true, supportsAttachments: true)
    private let http: ChannelHTTP
    private let resolveSecret: ChannelSecretResolver
    private let readBlob: ChannelBlobReader?
    private let ingestBlob: ChannelBlobIngestor?
    private let pollingInterval: Duration
    private static let apiOrigins: Set<String> = ["https://discord.com"]
    private static let fileOrigins: Set<String> = ["https://cdn.discordapp.com", "https://media.discordapp.net"]

    public init(
        session: URLSession = .shared,
        pollingInterval: Duration = .seconds(3),
        resolveSecret: @escaping ChannelSecretResolver,
        readBlob: ChannelBlobReader? = nil,
        ingestBlob: ChannelBlobIngestor? = nil,
        sleep: @escaping ChannelSleep = { try await Task.sleep(for: $0) }
    ) {
        http = .init(session: session, sleep: sleep)
        self.pollingInterval = pollingInterval
        self.resolveSecret = resolveSecret
        self.readBlob = readBlob
        self.ingestBlob = ingestBlob
    }

    public func profile(connection: ChannelConnection) async throws -> ChannelProfile? {
        let token = try await resolveSecret(connection.secretReference)
        let json = try await api(path: "/users/@me", method: "GET", token: token, connection: connection)
        guard let id = json["id"] as? String else { return nil }
        let name = (json["global_name"] as? String) ?? (json["username"] as? String) ?? "Discord bot"
        var avatarURL: URL?
        if let avatar = json["avatar"] as? String { avatarURL = URL(string: "https://cdn.discordapp.com/avatars/\(id)/\(avatar).png") }
        return .init(id: id, displayName: name, avatarURL: avatarURL)
    }

    public func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        ChannelDemandStream { receive in try await consumeInbound(connection: connection, receive: receive) }.stream()
    }

    public func consumeInbound(connection: ChannelConnection,
                               receive: @escaping @Sendable (ChannelEnvelope) async throws -> Void) async throws {
                    let token = try await resolveSecret(connection.secretReference)
                    let own = try await profile(connection: connection)
                    let channels = SlackChannelConnector.channelIDs(connection.accountLabel)
                    guard !channels.isEmpty else { throw RESTChannelConnectorError.invalidConfiguration("Enter one or more Discord channel IDs.") }
                    if connection.channelCursors == nil, let legacy = connection.cursor,
                       !ChannelCursorValidation.isValid(legacy, platform: "discord") { throw RESTChannelConnectorError.invalidResponse }
                    var cursors = connection.channelCursors ?? Dictionary(uniqueKeysWithValues: Set(channels).compactMap { channel in
                        connection.cursor.map { (channel, $0) }
                    })
                    var windows = ChannelBacklogWindows()
                    while !Task.isCancelled {
                        var hasMoreWork = false
                        for channel in channels {
                            let selected: [ChannelBacklogMessage]
                            if let cached = windows.next(channel: channel) { selected = cached }
                            else {
                            let baseline = cursors[channel], expires = ContinuousClock.now.advanced(by: .seconds(60))
                            var before: String?, first = true, pages = 0
                            var collector = ChannelBacklogCollector(byteBudget: windows.remainingBytes, recordBudget: windows.remainingRecords)
                            while !Task.isCancelled {
                                pages += 1
                                guard pages <= 10_000 else { throw RESTChannelConnectorError.invalidResponse }
                                let messages = try await messagePage(channel: channel, after: first ? baseline : nil,
                                                                     before: before, token: token, connection: connection)
                                first = false
                                var oldestOnPage: String?, reachedBaseline = false
                                for message in messages {
                                    guard let id = message["id"] as? String, ChannelCursorValidation.isValid(id, platform: "discord") else { throw RESTChannelConnectorError.invalidResponse }
                                    if oldestOnPage == nil || id.compare(oldestOnPage!, options: .numeric) == .orderedAscending { oldestOnPage = id }
                                    if let baseline, id.compare(baseline, options: .numeric) != .orderedDescending {
                                        reachedBaseline = true; continue
                                    }
                                    let author = message["author"] as? [String: Any]
                                    guard author?["id"] as? String != own?.id, author?["bot"] as? Bool != true,
                                          message["webhook_id"] == nil else { continue }
                                    try collector.offer(id: id, payload: message)
                                }
                                if baseline == nil || reachedBaseline || messages.count < 100 { break }
                                guard let oldestOnPage,
                                      before.map({ oldestOnPage.compare($0, options: .numeric) == .orderedAscending }) ?? true else {
                                    throw RESTChannelConnectorError.invalidResponse
                                }
                                before = oldestOnPage
                            }
                            let batches = collector.batches()
                            selected = batches.first
                            windows.retain(batches.rest, channel: channel, expires: expires)
                            }
                            hasMoreWork = hasMoreWork || selected.count == 100
                            for item in selected {
                                try Task.checkCancellation()
                                let attachments = try await download(item.payload["attachments"] as? [[String: Any]] ?? [])
                                try await receive(Self.envelope(item.payload, id: item.id, channel: channel, connection: connection, attachments: attachments))
                                cursors[channel] = item.id
                            }
                        }
                        if !hasMoreWork { try await Task.sleep(for: pollingInterval) }
                    }
    }

    public func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        let token = try await resolveSecret(connection.secretReference)
        let channel = address.threadID ?? address.channelID
        let path = "/channels/\(Self.pathComponent(channel))/messages"
        var payload: [String: Any] = ["content": message.text, "nonce": idempotencyKey.uuidString, "enforce_nonce": true]
        if message.attachments.isEmpty {
            _ = try await api(path: path, method: "POST", token: token, connection: connection, payload: payload)
            return
        }
        guard let readBlob else { throw RESTChannelConnectorError.attachmentsRequireUpload }
        var files: [(ChannelAttachment, Data)] = []
        for attachment in message.attachments {
            let data = try await readBlob(attachment)
            try ChannelAttachmentPolicy.verify(attachment, data)
            files.append((attachment, data))
        }
        payload["attachments"] = files.enumerated().map { ["id": $0.offset, "filename": $0.element.0.filename] }
        let boundary = "Filicon-\(UUID().uuidString)"
        var body = Data()
        Self.appendPart(name: "payload_json", contentType: "application/json", data: try JSONSerialization.data(withJSONObject: payload), boundary: boundary, to: &body)
        for (index, file) in files.enumerated() {
            Self.appendPart(name: "files[\(index)]", filename: file.0.filename, contentType: file.0.mimeType, data: file.1, boundary: boundary, to: &body)
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        _ = try await api(path: path, method: "POST", token: token, connection: connection, body: body, contentType: "multipart/form-data; boundary=\(boundary)")
    }

    public func addReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        try await reaction(emoji, eventID: eventID, address: address, connection: connection, method: "PUT")
    }

    public func removeReaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection) async throws {
        try await reaction(emoji, eventID: eventID, address: address, connection: connection, method: "DELETE")
    }

    private func reaction(_ emoji: String, eventID: String, address: ChannelAddress, connection: ChannelConnection, method: String) async throws {
        let token = try await resolveSecret(connection.secretReference)
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? emoji
        let path = "/channels/\(Self.pathComponent(address.channelID))/messages/\(Self.pathComponent(eventID))/reactions/\(encoded)/@me"
        _ = try await api(path: path, method: method, token: token, connection: connection)
    }

    private func messagePage(channel: String, after: String?, before: String?, token: String, connection: ChannelConnection) async throws -> [[String: Any]] {
        var components = URLComponents(string: "https://discord.com/api/v10/channels/\(Self.pathComponent(channel))/messages")!
        components.queryItems = [.init(name: "limit", value: "100")]
        if let after { components.queryItems?.append(.init(name: "after", value: after)) }
        if let before { components.queryItems?.append(.init(name: "before", value: before)) }
        var request = URLRequest(url: components.url!, timeoutInterval: 30)
        request.setValue(Self.authorization(token, connection: connection), forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(request, origins: Self.apiOrigins)
        try Self.validate(response, data: data)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw RESTChannelConnectorError.invalidResponse }
        return json
    }

    private func download(_ values: [[String: Any]]) async throws -> [ChannelAttachment] {
        guard !values.isEmpty else { return [] }
        guard let ingestBlob else { throw RESTChannelConnectorError.attachmentsRequireUpload }
        var result: [ChannelAttachment] = []
        for value in values {
            let name = value["filename"] as? String ?? "Discord file"
            let advertisedSize = Int64(value["size"] as? Int ?? -1)
            guard advertisedSize >= 0, advertisedSize <= ChannelAttachmentPolicy.maximumBytes else { throw RESTChannelConnectorError.attachmentTooLarge(name) }
            guard let url = (value["url"] as? String).flatMap(URL.init(string:)), Self.fileOrigins.contains(ChannelHTTP.origin(url)) else { throw RESTChannelConnectorError.unsafeRemoteURL }
            let (data, response) = try await http.data(URLRequest(url: url, timeoutInterval: 60), origins: Self.fileOrigins, maximumBytes: Int(advertisedSize))
            if response.statusCode == 429 || (500..<600).contains(response.statusCode) { throw RESTChannelConnectorError.temporarilyUnavailable(response.statusCode) }
            guard (200..<300).contains(response.statusCode), Int64(data.count) == advertisedSize else { throw RESTChannelConnectorError.attachmentIntegrity }
            let mime = ChannelAttachmentPolicy.detectedMIMEType(data)
            try ChannelAttachmentPolicy.validate(filename: name, mimeType: mime, count: Int64(data.count))
            let attachment = try await ingestBlob(data, name, mime)
            try ChannelAttachmentPolicy.verify(attachment, data)
            result.append(attachment)
        }
        return result
    }

    private func api(path: String, method: String, token: String, connection: ChannelConnection, payload: [String: Any]? = nil, body: Data? = nil, contentType: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://discord.com/api/v10\(path)")!, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue(Self.authorization(token, connection: connection), forHTTPHeaderField: "Authorization")
        if let payload { request.httpBody = try JSONSerialization.data(withJSONObject: payload); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let body { request.httpBody = body; request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await http.data(request, origins: Self.apiOrigins)
        try Self.validate(response, data: data)
        if data.isEmpty { return [:] }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RESTChannelConnectorError.invalidResponse }
        return json
    }

    private static func validate(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 429 || (500..<600).contains(response.statusCode) {
            throw RESTChannelConnectorError.temporarilyUnavailable(response.statusCode)
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            let detail = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String) ?? "Discord authorization failed"
            throw ChannelServiceError.authExpired(detail)
        }
        guard (200..<300).contains(response.statusCode) else {
            let detail = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String) ?? "Discord request failed (HTTP \(response.statusCode))"
            throw RESTChannelConnectorError.remote(detail)
        }
    }

    private static func authorization(_ token: String, connection: ChannelConnection) -> String {
        connection.authKind == .oauth ? "Bearer \(token)" : "Bot \(token)"
    }

    private static func envelope(_ message: [String: Any], id: String, channel: String, connection: ChannelConnection, attachments: [ChannelAttachment]) -> ChannelEnvelope {
        let author = message["author"] as? [String: Any]
        let reference = message["message_reference"] as? [String: Any]
        let threadID = (message["thread"] as? [String: Any])?["id"] as? String ?? reference?["message_id"] as? String
        let reactions = (message["reactions"] as? [[String: Any]] ?? []).compactMap { item -> ChannelReaction? in
            guard let emojiValue = item["emoji"] as? [String: Any], let emoji = (emojiValue["name"] as? String) ?? (emojiValue["id"] as? String) else { return nil }
            return .init(emoji: emoji, count: item["count"] as? Int ?? 0)
        }
        let date = (message["timestamp"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        return .init(connectionID: connection.id, externalEventID: id,
                     address: .init(platform: "discord", channelID: channel, threadID: threadID),
                     senderID: author?["id"] as? String ?? "discord",
                     senderDisplayName: author?["global_name"] as? String ?? author?["username"] as? String ?? "Discord",
                     text: message["content"] as? String ?? "", timestamp: date, cursor: id,
                     attachments: attachments, reactions: reactions, channelScopedIdentity: true)
    }


    private static func newer(_ value: String, _ current: String?) -> String {
        current.map { value.compare($0, options: .numeric) == .orderedDescending ? value : $0 } ?? value
    }
    private static func pathComponent(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value }
    private static func appendPart(name: String, filename: String? = nil, contentType: String, data: Data, boundary: String, to body: inout Data) {
        body.append(Data("--\(boundary)\r\n".utf8))
        var disposition = "Content-Disposition: form-data; name=\"\(name)\""
        if let filename {
            let safe = filename.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || $0 == "\"" ? "_" : String($0) }.joined()
            disposition += "; filename=\"\(safe)\""
        }
        body.append(Data("\(disposition)\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }
}
