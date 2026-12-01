import Foundation

/// Incremental SSE framing. A caller bounds the total input size; individual
/// UTF-8 sequences, lines, CRLFs and events may cross arbitrary network chunks.
struct MCPServerEventStream {
    private let maximumEventBytes: Int?
    private var eventBytes = 0
    private var line = [UInt8]()
    private var fields = [String]()
    private var previousCR = false
    private var firstLine = true
    private var lastEventID: String?
    private var hasIDField = false
    private var eventType = ""

    init(maximumEventBytes: Int? = nil) { self.maximumEventBytes = maximumEventBytes }

    mutating func append(_ data: Data, onEvent: (Data) throws -> Void) throws {
        try appendWithMetadata(data, onEvent: { data, _ in
            if let data { try onEvent(data) }
        }, onRetry: { _ in })
    }

    /// Delivers complete dispatch boundaries, including empty priming events.
    /// An incomplete final block never advances the reconnect cursor.
    mutating func appendWithMetadata(_ data: Data, onEvent: (Data?, String?) throws -> Void,
                                     onRetry: (UInt64) -> Void) throws {
        try appendWithEventType(data, onEvent: { data, id, _ in try onEvent(data, id) }, onRetry: onRetry)
    }

    /// Older HTTP+SSE servers distinguish endpoint and message events by type.
    mutating func appendWithEventType(_ data: Data, onEvent: (Data?, String?, String) throws -> Void,
                                      onRetry: (UInt64) -> Void) throws {
        for byte in data {
            if previousCR {
                previousCR = false
                if byte == 0x0a { continue }
            }
            if let maximumEventBytes {
                guard eventBytes < maximumEventBytes else { throw MCPError.outputLimitExceeded }
                eventBytes += 1
            }
            switch byte {
            case 0x0d: try finishLine(onEvent: onEvent, onRetry: onRetry); previousCR = true
            case 0x0a: try finishLine(onEvent: onEvent, onRetry: onRetry)
            default: line.append(byte)
            }
        }
    }

    mutating func end(onEvent: (Data) throws -> Void) throws {
        // SSE dispatches only on a blank line; an incomplete last event is lost.
    }

    private mutating func finishLine(onEvent: (Data?, String?, String) throws -> Void, onRetry: (UInt64) -> Void) throws {
        if firstLine {
            firstLine = false
            if line.starts(with: [0xef, 0xbb, 0xbf]) { line.removeFirst(3) }
        }
        guard let value = String(bytes: line, encoding: .utf8) else {
            throw MCPError.malformedMessage("SSE was not UTF-8")
        }
        line.removeAll(keepingCapacity: true)
        if value.isEmpty {
            eventBytes = 0
            let dispatchedType = eventType.isEmpty ? "message" : eventType
            eventType = ""
            guard !fields.isEmpty || hasIDField else { return }
            let message = fields.joined(separator: "\n")
            fields.removeAll(keepingCapacity: true)
            hasIDField = false
            // MCP permits a priming event with an empty data field.
            try onEvent(message.isEmpty ? nil : Data(message.utf8), lastEventID, dispatchedType)
        } else if value == "data" {
            fields.append("")
        } else if value.hasPrefix("data:") {
            var field = value.dropFirst(5)
            if field.first == " " { field = field.dropFirst() }
            fields.append(String(field))
        } else if value == "event" || value.hasPrefix("event:") {
            var field = value == "event" ? Substring() : value.dropFirst(6)
            if field.first == " " { field = field.dropFirst() }
            eventType = String(field)
        } else if value == "id" || value.hasPrefix("id:") {
            var field = value == "id" ? Substring() : value.dropFirst(3)
            if field.first == " " { field = field.dropFirst() }
            if !field.contains("\0") { lastEventID = String(field); hasIDField = true }
        } else if value.hasPrefix("retry:") {
            var field = value.dropFirst(6)
            if field.first == " " { field = field.dropFirst() }
            if !field.isEmpty, field.utf8.allSatisfy({ (48...57).contains($0) }) {
                onRetry(UInt64(field) ?? .max)
            }
        }
    }
}
