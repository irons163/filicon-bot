import CryptoKit
import Foundation
import Security

public enum MicrosoftTeamsIdentityError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration, invalidCallback, expired, superseded, authorizationRejected
    case invalidResponse, responseTooLarge, unsafeRedirect, network

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Microsoft identity configuration is invalid."
        case .invalidCallback: "Microsoft identity callback is invalid."
        case .expired: "Microsoft identity authorization expired."
        case .superseded: "Microsoft identity authorization was cancelled or replaced."
        case .authorizationRejected: "Microsoft identity authorization was rejected."
        case .invalidResponse: "Microsoft identity returned an invalid response."
        case .responseTooLarge: "Microsoft identity response exceeded its safety limit."
        case .unsafeRedirect: "Microsoft identity refused an unexpected redirect."
        case .network: "Microsoft identity could not be verified."
        }
    }
}

public struct MicrosoftTeamsAuthorizationRequest: Sendable, Equatable {
    public let url: URL
    public let state: String
    public let expiresAt: Date
}

/// Identifies one cached sign-in in the host's durable authorization state.
/// The host allocates a fresh ID for each sign-in and rechecks it alongside
/// the authenticated Filicon login before restoring or admitting work.
public struct MicrosoftTeamsSessionCacheContext: Sendable {
    public let id: UUID
    public let hostLoginRevision: UUID

    public init(id: UUID, hostLoginRevision: UUID) {
        self.id = id
        self.hostLoginRevision = hostLoginRevision
    }

    fileprivate var storageKey: String { "teams.sign-in.\(id.uuidString.lowercased())" }
}

/// An ephemeral Microsoft identity, verified with Graph using the token from a
/// tenant-specific authorization-code exchange. It does not prove a webhook
/// sender or grant automation authority by itself and is intentionally not
/// Codable or publicly constructible.
public struct MicrosoftTeamsVerifiedIdentity: Sendable, Equatable {
    public let accountID: String
    public let tenantID: UUID
    public let userID: UUID
    public let expiresAt: Date
    fileprivate let token: UUID
    fileprivate let deadline: ContinuousClock.Instant
}

/// A process-local, revocable fence for a single Graph-verified identity.
/// It contains no access token and cannot be constructed from event data.
public final class MicrosoftTeamsIdentityLease: @unchecked Sendable {
    private let lock = NSLock()
    private let identity: MicrosoftTeamsVerifiedIdentity
    private let now: @Sendable () -> Date
    private var active = true
    private var hostExpiry: Date?
    private var hostDeadline: ContinuousClock.Instant?
    private var persistenceFence: (@Sendable (() throws -> Void) throws -> Void)?

    fileprivate init(identity: MicrosoftTeamsVerifiedIdentity, now: @escaping @Sendable () -> Date) {
        self.identity = identity; self.now = now
    }
    /// Correlates queued work with this particular sign-in, not with a later
    /// sign-in for the same account and user. It is not an authority by itself.
    public var id: UUID { identity.token }
    public func invalidate() { lock.lock(); active = false; lock.unlock() }

    public func bindToPersistence(_ fence: @escaping @Sendable (() throws -> Void) throws -> Void) throws {
        try lock.withLock {
            guard active, persistenceFence == nil else { throw MicrosoftTeamsIdentityError.superseded }
            try fence {}
            persistenceFence = fence
        }
    }

    /// The host may only shorten this lease when its own session expires.
    /// Keeping a monotonic deadline prevents a wall-clock rewind from reviving it.
    public func restrictToHostExpiry(_ expiry: Date?) {
        guard let expiry else { return }
        lock.lock(); defer { lock.unlock() }
        let interval = expiry.timeIntervalSince(now())
        let deadline = ContinuousClock.now.advanced(by: .seconds(interval.isFinite ? max(0, min(interval, 3_155_760_000)) : 0))
        hostExpiry = hostExpiry.map { min($0, expiry) } ?? expiry
        hostDeadline = hostDeadline.map { min($0, deadline) } ?? deadline
    }

    /// Executes a synchronous authorization handoff while the original
    /// account, tenant, user and both expiry clocks remain current.
    public func commit(accountID: String, tenantID: UUID, userID: UUID,
                       expirationLimit: Date? = nil,
                       operation: () throws -> Void) throws {
        try commitWithExpiry(accountID: accountID, tenantID: tenantID, userID: userID,
                             expirationLimit: expirationLimit) { _ in try operation() }
    }

    /// Reads the expiry under the same lock as the identity handoff, so a
    /// receipt captures the effective limit of the Microsoft and host logins.
    public func commitWithExpiry(accountID: String, tenantID: UUID, userID: UUID,
                                 expirationLimit: Date? = nil, operation: (Date) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard active else { throw MicrosoftTeamsIdentityError.superseded }
        let time = now()
        let expiry = min(identity.expiresAt, hostExpiry ?? identity.expiresAt)
        guard expiry > time, identity.deadline > ContinuousClock.now,
              hostDeadline.map({ $0 > ContinuousClock.now }) ?? true else {
            active = false; throw MicrosoftTeamsIdentityError.expired
        }
        guard identity.accountID == accountID, identity.tenantID == tenantID, identity.userID == userID else {
            throw MicrosoftTeamsIdentityError.authorizationRejected
        }
        if let expirationLimit, !(expirationLimit > time) { throw MicrosoftTeamsIdentityError.expired }
        let limit = expirationLimit.map { min(expiry, $0) } ?? expiry
        if let persistenceFence {
            try persistenceFence { try operation(limit) }
        } else {
            try operation(limit)
        }
    }
}

private final class MicrosoftIdentityNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Owns a single account-scoped, short-lived sign-in attempt. The caller must
/// invalidate it when the host account changes or signs out. A host may opt
/// into short-lived access-token caching with a secure account secret store.
public actor MicrosoftTeamsIdentityCoordinator {
    private struct Pending: Sendable {
        let accountID: String
        let tenantID: UUID
        let clientID: UUID
        let redirectURI: URL
        let verifier: String
        let state: String
        let expiresAt: Date
        let deadline: ContinuousClock.Instant
        let generation: UInt64
    }
    private struct TokenResponse: Decodable {
        let accessToken: String
        let tokenType: String
        let expiresIn: Int
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", tokenType = "token_type", expiresIn = "expires_in"
        }
    }
    private struct GraphUser: Decodable { let id: String }
    private struct GraphOrganization: Decodable { let id: String }
    private struct CachedSession: Codable {
        let version: UInt8
        let id: UUID
        let hostLoginRevision: UUID
        let accountID: String
        let tenantID: UUID
        let userID: UUID
        let leaseID: UUID
        let issuedAt: Date
        let expiresAt: Date
        let bearer: String
    }
    private struct GraphOrganizations: Decodable {
        let value: [GraphOrganization]
        enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink" }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard !values.contains(.nextLink) else { throw MicrosoftTeamsIdentityError.invalidResponse }
            value = try values.decode([GraphOrganization].self, forKey: .value)
        }
    }

    private static let graphUserURL = URL(string: "https://graph.microsoft.com/v1.0/me?%24select=id")!
    private static let graphOrganizationsURL = URL(string: "https://graph.microsoft.com/v1.0/organization?%24select=id")!
    private static let maxResponseBytes = 65_536
    private let session: URLSession
    private let sessionCache: (any AccountSecretStore)?
    private let now: @Sendable () -> Date
    private var pending: Pending?
    private var active: MicrosoftTeamsVerifiedIdentity?
    private var activeLease: MicrosoftTeamsIdentityLease?
    private var generation: UInt64 = 0
    private var cacheWrites: [UUID: Task<Void, any Error>] = [:]

    public init(session: URLSession? = nil, now: @escaping @Sendable () -> Date = Date.init,
                sessionCache: (any AccountSecretStore)? = nil) {
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil; configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil; configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 15; configuration.timeoutIntervalForResource = 30
            self.session = URLSession(configuration: configuration)
        }
        self.now = now
        self.sessionCache = sessionCache
    }

    deinit { activeLease?.invalidate() }

    public func begin(accountID: String, tenantID: UUID, clientID: UUID, redirectURI: URL,
                      validFor: TimeInterval = 300) throws -> MicrosoftTeamsAuthorizationRequest {
        guard Self.validAccountID(accountID), Self.validRedirect(redirectURI), tenantID != Self.zeroUUID,
              clientID != Self.zeroUUID, validFor.isFinite, validFor > 0 else {
            throw MicrosoftTeamsIdentityError.invalidConfiguration
        }
        let state = try Self.randomURLSafe(byteCount: 32), verifier = try Self.randomURLSafe(byteCount: 48)
        let lifetime = min(validFor, 600), expiresAt = now().addingTimeInterval(lifetime)
        let deadline = ContinuousClock.now.advanced(by: .seconds(lifetime))
        generation &+= 1; activeLease?.invalidate(); activeLease = nil; active = nil
        pending = .init(accountID: accountID, tenantID: tenantID, clientID: clientID, redirectURI: redirectURI,
                        verifier: verifier, state: state, expiresAt: expiresAt, deadline: deadline, generation: generation)
        var components = URLComponents(url: Self.endpoint(tenantID, action: "authorize"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "client_id", value: clientID.uuidString.lowercased()),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirectURI.absoluteString),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: "https://graph.microsoft.com/User.Read"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))),
            .init(name: "code_challenge_method", value: "S256")
        ]
        guard let url = components.url else { pending = nil; throw MicrosoftTeamsIdentityError.invalidConfiguration }
        return .init(url: url, state: state, expiresAt: expiresAt)
    }

    public func complete(callbackURL: URL, accountID: String, cacheContext: MicrosoftTeamsSessionCacheContext? = nil)
        async throws -> MicrosoftTeamsVerifiedIdentity {
        guard let expected = pending else { throw MicrosoftTeamsIdentityError.superseded }
        guard Self.sameCallback(callbackURL, expected.redirectURI),
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              components.fragment == nil else { throw MicrosoftTeamsIdentityError.invalidCallback }
        let items = components.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        let codes = items.filter { $0.name == "code" }
        guard states.count == 1, codes.count == 1, states[0].value == expected.state,
              let code = codes[0].value, !code.isEmpty, code.utf8.count <= 8_192,
              !items.contains(where: { $0.name == "error" }) else { throw MicrosoftTeamsIdentityError.invalidCallback }
        pending = nil
        guard accountID == expected.accountID else { invalidate(); throw MicrosoftTeamsIdentityError.superseded }
        try requireCurrent(expected)
        var tokenRequest = URLRequest(url: Self.endpoint(expected.tenantID, action: "token"),
                                      cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        tokenRequest.httpMethod = "POST"; tokenRequest.httpShouldHandleCookies = false
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        tokenRequest.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        tokenRequest.httpBody = Self.form([
            ("grant_type", "authorization_code"), ("client_id", expected.clientID.uuidString.lowercased()),
            ("code", code), ("redirect_uri", expected.redirectURI.absoluteString),
            ("code_verifier", expected.verifier), ("scope", "https://graph.microsoft.com/User.Read")
        ])
        let tokenRequestTime = now(), tokenRequestInstant = ContinuousClock.now
        let tokenData = try await data(for: tokenRequest)
        try requireCurrent(expected)
        let response: TokenResponse
        do { response = try JSONDecoder().decode(TokenResponse.self, from: tokenData) }
        catch { throw MicrosoftTeamsIdentityError.invalidResponse }
        guard response.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame,
              (1...86_400).contains(response.expiresIn), Self.validBearer(response.accessToken) else {
            throw MicrosoftTeamsIdentityError.invalidResponse
        }
        let tokenExpiry = tokenRequestTime.addingTimeInterval(TimeInterval(response.expiresIn))
        let tokenDeadline = tokenRequestInstant.advanced(by: .seconds(response.expiresIn))
        let userID = try await verifiedGraphUser(tenantID: expected.tenantID, bearer: response.accessToken) {
            try requireCurrent(expected)
        }
        guard tokenExpiry > now(), tokenDeadline > ContinuousClock.now else { throw MicrosoftTeamsIdentityError.expired }
        let identity = MicrosoftTeamsVerifiedIdentity(accountID: expected.accountID, tenantID: expected.tenantID,
            userID: userID, expiresAt: tokenExpiry, token: UUID(), deadline: tokenDeadline)
        if let cacheContext {
            let record = CachedSession(version: 1, id: cacheContext.id, hostLoginRevision: cacheContext.hostLoginRevision,
                accountID: accountID, tenantID: expected.tenantID, userID: userID, leaseID: identity.token,
                issuedAt: tokenRequestTime, expiresAt: tokenExpiry, bearer: response.accessToken)
            try await saveSession(record, context: cacheContext)
            try requireCurrent(expected)
            guard tokenExpiry > now(), tokenDeadline > ContinuousClock.now else { throw MicrosoftTeamsIdentityError.expired }
        }
        install(identity)
        return identity
    }

    /// Rebuilds the original in-memory lease only after Graph revalidates the
    /// cached bearer for the same account, tenant, user and original expiry.
    public func restore(accountID: String, cacheContext: MicrosoftTeamsSessionCacheContext)
        async throws -> MicrosoftTeamsVerifiedIdentity? {
        guard Self.validAccountID(accountID), let sessionCache else { throw MicrosoftTeamsIdentityError.invalidConfiguration }
        guard pending == nil, active == nil else { throw MicrosoftTeamsIdentityError.superseded }
        generation &+= 1
        let operation = generation
        guard let bytes = try await sessionCache.read(cacheContext.storageKey) else { return nil }
        guard bytes.count <= Self.maxResponseBytes else { throw MicrosoftTeamsIdentityError.invalidResponse }
        let saved: CachedSession
        do { saved = try JSONDecoder().decode(CachedSession.self, from: bytes) }
        catch { throw MicrosoftTeamsIdentityError.invalidResponse }
        guard saved.version == 1, saved.id == cacheContext.id, saved.tenantID != Self.zeroUUID,
              saved.userID != Self.zeroUUID, saved.leaseID != Self.zeroUUID, Self.validBearer(saved.bearer),
              (0...86_400).contains(saved.expiresAt.timeIntervalSince(saved.issuedAt)) else {
            throw MicrosoftTeamsIdentityError.invalidResponse
        }
        guard saved.accountID == accountID, saved.hostLoginRevision == cacheContext.hostLoginRevision else { return nil }
        let time = now()
        guard saved.issuedAt <= time, saved.expiresAt > time else { return nil }
        let deadline = ContinuousClock.now.advanced(by: .seconds(saved.expiresAt.timeIntervalSince(time)))
        func check() throws {
            try Task.checkCancellation()
            guard generation == operation else { throw MicrosoftTeamsIdentityError.superseded }
            guard now() >= saved.issuedAt, now() < saved.expiresAt, ContinuousClock.now < deadline else {
                throw MicrosoftTeamsIdentityError.expired
            }
        }
        try check()
        let userID = try await verifiedGraphUser(tenantID: saved.tenantID, bearer: saved.bearer, check: check)
        guard userID == saved.userID else { throw MicrosoftTeamsIdentityError.authorizationRejected }
        let latest = try await sessionCache.read(cacheContext.storageKey)
        try check()
        guard latest == bytes else { throw MicrosoftTeamsIdentityError.superseded }
        let identity = MicrosoftTeamsVerifiedIdentity(accountID: accountID, tenantID: saved.tenantID,
            userID: userID, expiresAt: saved.expiresAt, token: saved.leaseID, deadline: deadline)
        install(identity)
        return identity
    }

    /// The host revokes its durable authorization first. Wait for a pending
    /// write using this ID so it cannot put the cached bearer back afterward.
    public func discardCachedSession(_ context: MicrosoftTeamsSessionCacheContext) async throws {
        invalidate()
        try await removeCachedSession(context)
    }

    /// Called after the host has revoked the persisted session. Removing a
    /// superseded cache entry must leave a newer in-memory selection intact.
    public func removeCachedSession(_ context: MicrosoftTeamsSessionCacheContext) async throws {
        if let write = cacheWrites[context.id] { _ = await write.result }
        try await sessionCache?.delete(context.storageKey)
    }

    private func saveSession(_ record: CachedSession, context: MicrosoftTeamsSessionCacheContext) async throws {
        guard let sessionCache, cacheWrites[context.id] == nil else { throw MicrosoftTeamsIdentityError.invalidConfiguration }
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= Self.maxResponseBytes else { throw MicrosoftTeamsIdentityError.invalidResponse }
        let write = Task { try await sessionCache.write(bytes, for: context.storageKey) }
        cacheWrites[context.id] = write
        defer { cacheWrites[context.id] = nil }
        try await write.value
    }

    private func install(_ identity: MicrosoftTeamsVerifiedIdentity) {
        activeLease = MicrosoftTeamsIdentityLease(identity: identity, now: now)
        active = identity
    }

    private func verifiedGraphUser(tenantID: UUID, bearer: String, check: () throws -> Void) async throws -> UUID {
        let userData = try await graphData(Self.graphUserURL, bearer: bearer)
        try check()
        let user: GraphUser
        do { user = try JSONDecoder().decode(GraphUser.self, from: userData) }
        catch { throw MicrosoftTeamsIdentityError.invalidResponse }
        guard let userID = Self.uuid(user.id) else { throw MicrosoftTeamsIdentityError.invalidResponse }
        let organizationData = try await graphData(Self.graphOrganizationsURL, bearer: bearer)
        try check()
        let organizations: GraphOrganizations
        do { organizations = try JSONDecoder().decode(GraphOrganizations.self, from: organizationData) }
        catch { throw MicrosoftTeamsIdentityError.invalidResponse }
        guard organizations.value.count == 1, let tenant = Self.uuid(organizations.value[0].id),
              tenant == tenantID else { throw MicrosoftTeamsIdentityError.invalidResponse }
        return userID
    }

    public func isCurrent(_ identity: MicrosoftTeamsVerifiedIdentity, accountID: String) -> Bool {
        guard active == identity else { return false }
        guard identity.accountID == accountID else { invalidate(); return false }
        guard identity.expiresAt > now(), identity.deadline > ContinuousClock.now else {
            activeLease?.invalidate(); activeLease = nil; active = nil
            return false
        }
        guard let activeLease, (try? activeLease.commit(accountID: identity.accountID, tenantID: identity.tenantID, userID: identity.userID) {}) != nil else {
            self.activeLease = nil; active = nil
            return false
        }
        return true
    }

    public func invalidate() {
        generation &+= 1; pending = nil; activeLease?.invalidate(); activeLease = nil; active = nil
    }

    public func lease(for identity: MicrosoftTeamsVerifiedIdentity, accountID: String) throws -> MicrosoftTeamsIdentityLease {
        guard isCurrent(identity, accountID: accountID), let activeLease else { throw MicrosoftTeamsIdentityError.superseded }
        return activeLease
    }

    private func requireCurrent(_ expected: Pending) throws {
        try Task.checkCancellation()
        guard generation == expected.generation else { throw MicrosoftTeamsIdentityError.superseded }
        guard expected.expiresAt > now(), expected.deadline > ContinuousClock.now else { throw MicrosoftTeamsIdentityError.expired }
    }

    private func graphData(_ url: URL, bearer: String) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"; request.httpShouldHandleCookies = false
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return try await data(for: request)
    }

    private func data(for request: URLRequest) async throws -> Data {
        do {
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { [session] in
                    let (stream, response) = try await session.bytes(for: request, delegate: MicrosoftIdentityNoRedirect())
                    defer { stream.task.cancel() }
                    guard let http = response as? HTTPURLResponse, http.url == request.url else {
                        throw MicrosoftTeamsIdentityError.unsafeRedirect
                    }
                    guard !(300..<400).contains(http.statusCode) else { throw MicrosoftTeamsIdentityError.unsafeRedirect }
                    if http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
                        throw MicrosoftTeamsIdentityError.network
                    }
                    guard (200..<300).contains(http.statusCode) else { throw MicrosoftTeamsIdentityError.authorizationRejected }
                    guard response.expectedContentLength <= Int64(Self.maxResponseBytes) else { throw MicrosoftTeamsIdentityError.responseTooLarge }
                    var data = Data()
                    for try await byte in stream {
                        try Task.checkCancellation()
                        guard data.count < Self.maxResponseBytes else { throw MicrosoftTeamsIdentityError.responseTooLarge }
                        data.append(byte)
                    }
                    return data
                }
                group.addTask { try await Task.sleep(for: .seconds(30)); throw MicrosoftTeamsIdentityError.network }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw MicrosoftTeamsIdentityError.network }
                return result
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as MicrosoftTeamsIdentityError { throw error }
        catch { throw MicrosoftTeamsIdentityError.network }
    }

    private static func endpoint(_ tenant: UUID, action: String) -> URL {
        URL(string: "https://login.microsoftonline.com/\(tenant.uuidString.lowercased())/oauth2/v2.0/\(action)")!
    }
    private static let zeroUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private static func validAccountID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
    private static func validRedirect(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && (url.port.map { (1...65_535).contains($0) } ?? false)
            && url.path == "/oauth/callback" && url.query == nil && url.fragment == nil && url.user == nil && url.password == nil
    }
    private static func sameCallback(_ callback: URL, _ expected: URL) -> Bool {
        callback.scheme == expected.scheme && callback.host == expected.host && callback.port == expected.port
            && callback.path == expected.path && callback.user == nil && callback.password == nil
    }
    private static func uuid(_ value: String) -> UUID? {
        guard value.utf8.count == 36, let uuid = UUID(uuidString: value), uuid != zeroUUID,
              uuid.uuidString.lowercased() == value.lowercased() else { return nil }
        return uuid
    }
    private static func validBearer(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 32_768 else { return false }
        var hasContent = false, padding = false
        for byte in value.utf8 {
            if byte == 0x3D { padding = true; continue }
            guard !padding, (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                    || (0x30...0x39).contains(byte) || [0x2D, 0x2E, 0x5F, 0x7E, 0x2B, 0x2F].contains(byte) else { return false }
            hasContent = true
        }
        return hasContent
    }
    private static func randomURLSafe(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MicrosoftTeamsIdentityError.invalidConfiguration
        }
        return base64url(Data(bytes))
    }
    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func form(_ fields: [(String, String)]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let text = fields.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\(value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&")
        return Data(text.utf8)
    }
}
