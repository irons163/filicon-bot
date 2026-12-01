import Foundation

/// Fixed Google endpoints for the opt-in Gmail MCP developer preview.
/// A desktop OAuth client and Google-side API access must be configured by
/// the user; creating this configuration alone does not establish access.
public enum GmailMCPSetup {
    public static let serverEndpoint = URL(string: "https://gmailmcp.googleapis.com/mcp/v1")!
    public static let setupGuide = URL(string: "https://developers.google.com/workspace/gmail/api/guides/configure-mcp-server")!
    public static let readScope = "https://www.googleapis.com/auth/gmail.readonly"
    public static let composeScope = "https://www.googleapis.com/auth/gmail.compose"

    public static func configuration(clientID: String, allowDrafts: Bool) throws -> MCPOAuthConfiguration {
        try MCPOAuthConfiguration(
            clientID: clientID,
            authorizationEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth?access_type=offline&prompt=consent")!,
            tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!,
            scopes: allowDrafts ? [readScope, composeScope] : [readScope]
        )
    }
}
