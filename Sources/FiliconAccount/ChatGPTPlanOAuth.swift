import CryptoKit
import Foundation
import Security

public struct ChatGPTPlanRegistration: Codable, Equatable, Identifiable, Sendable {
    public let clientID: String
    public let subject: String
    public let email: String?
    public let hostID: UUID
    public var id: String { clientID }
}

public struct ChatGPTPlanSession: Codable, Equatable, Sendable {
    public let registration: ChatGPTPlanRegistration
    public let accessToken: String
    public let refreshToken: String?
    public let idToken: String
    public let expiresAt: Date
    public let scopes: Set<String>

    public var canUsePlan: Bool { scopes.isSuperset(of: ["chatgpt.tokens.use.direct", "resource.invoke"]) }
}

public enum ChatGPTPlanOAuthError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration, invalidCallback, noPendingAuthorization, authorizationRejected, superseded
    case invalidTokenResponse, invalidIdentity, registrationMismatch, refreshRejected, serviceStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "The ChatGPT sign-in configuration is invalid."
        case .invalidCallback: "The ChatGPT sign-in response could not be verified."
        case .noPendingAuthorization: "Start a new ChatGPT sign-in attempt."
        case .authorizationRejected: "The ChatGPT sign-in was declined."
        case .superseded: "This ChatGPT sign-in attempt has ended."
        case .invalidTokenResponse: "ChatGPT returned an invalid authorization response."
        case .invalidIdentity: "The ChatGPT account identity could not be verified."
        case .registrationMismatch: "The response belongs to a different ChatGPT registration."
        case .refreshRejected: "This ChatGPT session has expired. Sign in again."
        case .serviceStatus(let status): "The ChatGPT sign-in service returned HTTP \(status)."
        }
    }
}

/// Public-client OAuth over a single-use IPv4 loopback callback. The caller
/// owns the listener and stores successful sessions under their registration.
public actor ChatGPTPlanOAuthClient {
    private static let issuer = "https://auth.openai.com"
    private static let authorizationEndpoint = URL(string: issuer + "/api/accounts/authorize")!
    private static let tokenEndpoint = URL(string: issuer + "/api/accounts/oauth/token")!
    private static let revocationEndpoint = URL(string: issuer + "/api/accounts/oauth/revoke")!
    private static let keysEndpoint = URL(string: issuer + "/.well-known/jwks.json")!
    private static let resource = "https://api.openai.com/v1"
    private static let registrationClientID = "dynamic_agent_client"
    private static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    private static let maximumTokenBytes = 32 * 1_024

    private struct Pending: Sendable {
        let redirectURI: URL
        let hostID: UUID
        let expectedRegistration: ChatGPTPlanRegistration?
        let state: String
        let nonce: String
        let verifier: String
        let expiresAt: Date
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let token_type: String
        let expires_in: Int
        let scope: String?
    }

    private let session: URLSession
    private let now: @Sendable () -> Date
    private var pending: Pending?
    private var revision = UUID()

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: configuration, delegate: ChatGPTAuthorizationRedirectDelegate(), delegateQueue: nil)
        self.now = Date.init
    }

    init(session: URLSession, now: @escaping @Sendable () -> Date) {
        self.session = session
        self.now = now
    }

    public func begin(redirectURI: URL, hostID: UUID, returning registration: ChatGPTPlanRegistration? = nil,
                      retainedIDToken: String? = nil, requestPlanConsent: Bool = false) throws -> AuthorizationRequest {
        guard Self.validRedirect(redirectURI, callback: false),
              registration.map({ $0.hostID == hostID && Self.validClientID($0.clientID) }) != false,
              retainedIDToken.map(Self.validToken) != false, retainedIDToken == nil || registration != nil else {
            throw ChatGPTPlanOAuthError.invalidConfiguration
        }
        let state = try Self.randomValue(), nonce = try Self.randomValue(), verifier = try Self.randomValue()
        let request = Pending(redirectURI: redirectURI, hostID: hostID, expectedRegistration: registration,
                              state: state, nonce: nonce, verifier: verifier, expiresAt: now().addingTimeInterval(600))
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var parameters = [
            "client_id": registration?.clientID ?? Self.registrationClientID, "redirect_uri": redirectURI.absoluteString,
            "ext_agent_host_id": "urn:uuid:" + hostID.uuidString.lowercased(), "response_type": "code",
            "resource": Self.resource, "scope": Self.scopes, "state": state, "nonce": nonce,
            "code_challenge": challenge, "code_challenge_method": "S256"
        ]
        if registration == nil { parameters["agent_name_hint"] = "Filicon" }
        if let retainedIDToken { parameters["id_token_hint"] = retainedIDToken }
        if requestPlanConsent { parameters["prompt"] = "consent" }
        var components = URLComponents(url: Self.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = Self.form(parameters)
        guard let url = components.url else { throw ChatGPTPlanOAuthError.invalidConfiguration }
        revision = UUID()
        pending = request
        return AuthorizationRequest(url: url, state: state)
    }

    public func cancel() {
        revision = UUID()
        pending = nil
    }

    public func complete(callback: URL) async throws -> ChatGPTPlanSession {
        guard let pending, pending.expiresAt > now() else { throw ChatGPTPlanOAuthError.noPendingAuthorization }
        guard Self.validRedirect(callback, callback: true), callback.port == pending.redirectURI.port,
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else {
            throw ChatGPTPlanOAuthError.invalidCallback
        }
        let fields = Dictionary(grouping: items, by: \.name)
        guard fields.values.allSatisfy({ $0.count == 1 }), fields["state"]?.first?.value == pending.state else {
            throw ChatGPTPlanOAuthError.invalidCallback
        }
        self.pending = nil
        let acceptedRevision = revision
        guard fields["error"] == nil else { throw ChatGPTPlanOAuthError.authorizationRejected }
        guard let code = fields["code"]?.first?.value, Self.validToken(code) else { throw ChatGPTPlanOAuthError.invalidCallback }
        let receivedClient = fields["client_id"]?.first?.value
        let clientID: String
        if let saved = pending.expectedRegistration {
            guard fields["client_id"] == nil || receivedClient == saved.clientID else {
                throw ChatGPTPlanOAuthError.registrationMismatch
            }
            clientID = saved.clientID
        } else {
            guard let receivedClient, Self.validClientID(receivedClient) else { throw ChatGPTPlanOAuthError.invalidCallback }
            clientID = receivedClient
        }
        let tokens = try await tokenResponse(form: ["grant_type": "authorization_code", "client_id": clientID, "code": code,
            "code_verifier": pending.verifier, "redirect_uri": pending.redirectURI.absoluteString, "resource": Self.resource])
        let result = try await verifiedSession(tokens, clientID: clientID, hostID: pending.hostID,
                                              expected: pending.expectedRegistration, nonce: pending.nonce, previous: nil)
        try Task.checkCancellation()
        guard acceptedRevision == revision else { throw ChatGPTPlanOAuthError.superseded }
        return result
    }

    /// Serialize calls for each registration in the caller's credential store
    /// because the refresh token may rotate on each successful request.
    public func refresh(_ previous: ChatGPTPlanSession) async throws -> ChatGPTPlanSession {
        let registration = previous.registration
        guard Self.validClientID(registration.clientID), let refreshToken = previous.refreshToken,
              Self.validToken(refreshToken) else {
            throw ChatGPTPlanOAuthError.refreshRejected
        }
        let tokens = try await tokenResponse(form: ["grant_type": "refresh_token", "client_id": registration.clientID,
                                                   "refresh_token": refreshToken, "resource": Self.resource])
        return try await verifiedSession(tokens, clientID: registration.clientID, hostID: registration.hostID,
                                         expected: registration, nonce: nil, previous: previous)
    }

    public func revoke(_ value: ChatGPTPlanSession) async throws {
        guard let refresh = value.refreshToken else { return }
        guard Self.validClientID(value.registration.clientID), Self.validToken(refresh) else {
            throw ChatGPTPlanOAuthError.invalidTokenResponse
        }
        let request = Self.post(to: Self.revocationEndpoint, form: ["token": refresh,
            "token_type_hint": "refresh_token", "client_id": value.registration.clientID])
        let (_, code) = try await read(request)
        guard code == 200 else { throw ChatGPTPlanOAuthError.serviceStatus(code) }
    }

    private func tokenResponse(form: [String: String]) async throws -> TokenResponse {
        let (body, status) = try await read(Self.post(to: Self.tokenEndpoint, form: form))
        guard status == 200 else {
            if status == 400, form["grant_type"] == "refresh_token",
               (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String == "invalid_grant" {
                throw ChatGPTPlanOAuthError.refreshRejected
            }
            throw ChatGPTPlanOAuthError.serviceStatus(status)
        }
        guard let tokens = try? JSONDecoder().decode(TokenResponse.self, from: body) else {
            throw ChatGPTPlanOAuthError.invalidTokenResponse
        }
        return tokens
    }

    private func verifiedSession(_ tokens: TokenResponse, clientID: String, hostID: UUID, expected: ChatGPTPlanRegistration?,
                                 nonce: String?, previous: ChatGPTPlanSession?) async throws -> ChatGPTPlanSession {
        let scopes = tokens.scope.map { Set($0.split(separator: " ").map(String.init)) } ?? previous?.scopes ?? []
        let refresh = tokens.refresh_token ?? previous?.refreshToken
        guard Self.validToken(tokens.access_token), tokens.token_type.caseInsensitiveCompare("Bearer") == .orderedSame,
              (1...31_622_400).contains(tokens.expires_in), refresh.map(Self.validToken) != false,
              let idToken = tokens.id_token ?? previous?.idToken, Self.validToken(idToken),
              scopes.count <= 64, scopes.allSatisfy({ $0.utf8.count <= 256 && Self.validToken($0) }) else {
            throw ChatGPTPlanOAuthError.invalidTokenResponse
        }
        let registration: ChatGPTPlanRegistration
        if let freshIDToken = tokens.id_token {
            let (keys, status) = try await read(URLRequest(url: Self.keysEndpoint))
            guard status == 200 else { throw ChatGPTPlanOAuthError.serviceStatus(status) }
            let identity = try ChatGPTPlanIDTokenVerifier.verify(freshIDToken, keys: keys, issuer: Self.issuer,
                                                                 clientID: clientID, nonce: nonce, now: now())
            guard expected.map({ $0.subject == identity.subject && $0.clientID == clientID && $0.hostID == hostID }) != false else {
                throw ChatGPTPlanOAuthError.registrationMismatch
            }
            registration = .init(clientID: clientID, subject: identity.subject, email: identity.email ?? expected?.email, hostID: hostID)
        } else {
            guard let previous else { throw ChatGPTPlanOAuthError.invalidTokenResponse }
            registration = previous.registration
        }
        try Task.checkCancellation()
        return .init(registration: registration, accessToken: tokens.access_token, refreshToken: refresh,
                     idToken: idToken, expiresAt: now().addingTimeInterval(TimeInterval(tokens.expires_in)), scopes: scopes)
    }

    private func read(_ request: URLRequest) async throws -> (Data, Int) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let limit = 160 * 1_024
        guard let http = response as? HTTPURLResponse, http.url == request.url, http.expectedContentLength <= limit else {
            throw ChatGPTPlanOAuthError.invalidTokenResponse
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw ChatGPTPlanOAuthError.invalidTokenResponse }
            body.append(byte)
        }
        try Task.checkCancellation()
        return (body, http.statusCode)
    }

    private static func validRedirect(_ url: URL, callback: Bool) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "http",
              parts.host == "127.0.0.1", let port = parts.port, (1...65_535).contains(port),
              parts.percentEncodedPath == "/oauth/callback", parts.fragment == nil,
              parts.user == nil, parts.password == nil else { return false }
        return callback || parts.percentEncodedQuery == nil
    }

    private static func validClientID(_ id: String) -> Bool {
        id != registrationClientID && (1...256).contains(id.utf8.count)
            && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private static func validToken(_ value: String) -> Bool {
        (1...maximumTokenBytes).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func post(to url: URL, form fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(form(fields).utf8)
        return request
    }

    private static func form(_ parameters: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return parameters.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
    }

    private static func randomValue() throws -> String {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ChatGPTPlanOAuthError.invalidConfiguration }
        return base64URL(data)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private final class ChatGPTAuthorizationRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
