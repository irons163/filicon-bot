import Foundation

/// A server-provided URL for an out-of-band user interaction. Parsing this
/// value does not fetch or open it and does not mean the user has consented.
public struct MCPElicitationURL: Sendable, Equatable {
    public let message: String
    public let url: URL
    public let originalURL: String
    public let host: String
    public let elicitationID: String?

    public init(params: MCPJSONValue?, requiresElicitationID: Bool) throws {
        guard let values = params?.objectValue, values["mode"] == .string("url"),
              let message = values["message"]?.stringValue, !message.isEmpty,
              message.utf8.count <= 16_384,
              let raw = values["url"]?.stringValue, !raw.isEmpty, raw.utf8.count <= 8_192,
              raw.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !raw.contains("\\"),
              let components = URLComponents(string: raw), let scheme = components.scheme?.lowercased(),
              let url = components.url, url.absoluteString == raw,
              let host = url.host(percentEncoded: true), !host.isEmpty, !host.contains("%"),
              components.user == nil, components.password == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())) else {
            throw MCPError.malformedMessage("Invalid URL elicitation request")
        }
        let identifier = values["elicitationId"]?.stringValue
        if let identifier {
            guard !identifier.isEmpty, identifier.utf8.count <= 1_024,
                  identifier.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw MCPError.malformedMessage("Invalid URL elicitation identifier")
            }
        } else if values["elicitationId"] != nil || requiresElicitationID {
            throw MCPError.malformedMessage("Invalid URL elicitation identifier")
        }
        self.message = message
        self.url = url
        self.originalURL = raw
        self.host = host
        self.elicitationID = identifier
    }
}
