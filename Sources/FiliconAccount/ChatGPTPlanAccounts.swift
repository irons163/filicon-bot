import Darwin
import Foundation

public struct ChatGPTPlanAccountStatus: Equatable, Sendable {
    public struct Account: Equatable, Identifiable, Sendable {
        public let registration: ChatGPTPlanRegistration
        public let isSignedIn: Bool
        public let canUsePlan: Bool
        public var id: String { registration.clientID }
    }

    public let accounts: [Account]
    public let activeClientID: String?
}

/// Keeps each registration's renewable session in its own Keychain item.
/// All app instances using a scope must share its local lock URL.
public actor ChatGPTPlanAccounts {
    public enum AccountError: LocalizedError, Equatable, Sendable {
        case storageUnavailable, unknownRegistration, notActive, planPermissionMissing, tooManyRegistrations

        public var errorDescription: String? {
            switch self {
            case .storageUnavailable: "ChatGPT account storage is unavailable."
            case .unknownRegistration: "This ChatGPT account registration is unavailable."
            case .notActive: "Select or sign in to this ChatGPT account before using it."
            case .planPermissionMissing: "Authorize ChatGPT plan usage to use this account for inference."
            case .tooManyRegistrations: "Remove an unused ChatGPT account registration before adding another."
            }
        }
    }

    private struct Archive: Codable {
        let hostID: UUID
        var registrations: [ChatGPTPlanRegistration] = []
        var activeClientID: String?
    }

    private static let maximumAccounts = 16
    private static let maximumArchiveBytes = 64 * 1_024
    private static let maximumSessionBytes = 128 * 1_024
    private let secrets: any AccountSecretStore
    private let credentialKey: String
    private let lockURL: URL
    private let oauth: ChatGPTPlanOAuthClient
    private let now: @Sendable () -> Date
    private var signInRevision = UUID()
    private var pendingSignInState: String?

    public init(secrets: any AccountSecretStore, credentialKey: String, lockURL: URL,
                oauth: ChatGPTPlanOAuthClient = ChatGPTPlanOAuthClient(), now: @escaping @Sendable () -> Date = Date.init) {
        self.secrets = secrets
        self.credentialKey = credentialKey
        self.lockURL = lockURL
        self.oauth = oauth
        self.now = now
    }

    public func status() async throws -> ChatGPTPlanAccountStatus {
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        guard let archive = try await read() else { return .init(accounts: [], activeClientID: nil) }
        return try await status(of: archive)
    }

    public func beginSignIn(redirectURI: URL, clientID: String? = nil) async throws -> AuthorizationRequest {
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        let stored = try await read()
        let archive = stored ?? Archive(hostID: UUID())
        if stored == nil { try await save(archive) }
        let registration = archive.registrations.first { $0.clientID == clientID }
        if clientID != nil, registration == nil { throw AccountError.unknownRegistration }
        if clientID == nil, archive.registrations.count >= Self.maximumAccounts { throw AccountError.tooManyRegistrations }
        let saved: ChatGPTPlanSession?
        if let registration { saved = try await readSession(for: registration) }
        else { saved = nil }
        let revision = UUID()
        signInRevision = revision
        pendingSignInState = nil
        let request = try await oauth.begin(redirectURI: redirectURI, hostID: archive.hostID,
                                            returning: registration, retainedIDToken: saved?.idToken,
                                            requestPlanConsent: saved?.canUsePlan == false)
        guard revision == signInRevision else { throw ChatGPTPlanOAuthError.superseded }
        pendingSignInState = request.state
        return request
    }

    public func cancelSignIn(state: String? = nil) async {
        if let state, state != pendingSignInState { return }
        signInRevision = UUID()
        pendingSignInState = nil
        await oauth.cancel()
    }

    public func completeSignIn(callback: URL) async throws -> ChatGPTPlanAccountStatus {
        let acceptedRevision = signInRevision
        let session = try await oauth.complete(callback: callback)
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        guard acceptedRevision == signInRevision else { throw ChatGPTPlanOAuthError.superseded }
        guard var archive = try await read(), archive.hostID == session.registration.hostID else {
            throw ChatGPTPlanOAuthError.registrationMismatch
        }
        let oldRegistration = archive.registrations.first { $0.clientID == session.registration.clientID }
        if let index = archive.registrations.firstIndex(where: { $0.clientID == session.registration.clientID }) {
            guard archive.registrations[index].subject == session.registration.subject else {
                throw ChatGPTPlanOAuthError.registrationMismatch
            }
            archive.registrations[index] = session.registration
        } else {
            guard archive.registrations.count < Self.maximumAccounts else { throw AccountError.tooManyRegistrations }
            archive.registrations.append(session.registration)
        }
        let oldSession: ChatGPTPlanSession?
        if let oldRegistration { oldSession = try await readSession(for: oldRegistration) }
        else { oldSession = nil }
        guard acceptedRevision == signInRevision else { throw ChatGPTPlanOAuthError.superseded }
        archive.activeClientID = session.registration.clientID
        try await saveSession(session)
        do { try await save(archive) }
        catch {
            if let oldSession { try? await saveSession(oldSession) }
            else { try? await secrets.delete(sessionKey(session.registration.clientID)) }
            throw error
        }
        if acceptedRevision == signInRevision { pendingSignInState = nil }
        return try await status(of: archive)
    }

    public func select(clientID: String) async throws -> ChatGPTPlanAccountStatus {
        await cancelSignIn()
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        guard var archive = try await read(), let registration = archive.registrations.first(where: { $0.clientID == clientID }) else {
            throw AccountError.unknownRegistration
        }
        guard try await readSession(for: registration) != nil else { throw AccountError.notActive }
        archive.activeClientID = clientID
        try await save(archive)
        return try await status(of: archive)
    }

    public func accessToken(for clientID: String) async throws -> String {
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        guard let archive = try await read(), archive.activeClientID == clientID,
              let registration = archive.registrations.first(where: { $0.clientID == clientID }),
              let saved = try await readSession(for: registration) else { throw AccountError.notActive }
        guard saved.canUsePlan else { throw AccountError.planPermissionMissing }
        try Task.checkCancellation()
        if saved.expiresAt.timeIntervalSince(now()) > 60 { return saved.accessToken }

        // Keep a successful rotating-token response even if the waiting chat
        // is cancelled. Holding the lock also serializes other app instances.
        let refresh = Task { [oauth] in try await oauth.refresh(saved) }
        let updated: ChatGPTPlanSession
        do { updated = try await refresh.value }
        catch ChatGPTPlanOAuthError.refreshRejected {
            try await secrets.delete(sessionKey(clientID))
            throw ChatGPTPlanOAuthError.refreshRejected
        }
        try await saveSession(updated)
        try Task.checkCancellation()
        guard updated.canUsePlan else { throw AccountError.planPermissionMissing }
        return updated.accessToken
    }

    /// Clears this account locally, then reports whether remote revocation was
    /// confirmed. Its registration is retained for later reauthorization.
    public func signOut(clientID: String) async throws -> (status: ChatGPTPlanAccountStatus, revokedRemotely: Bool) {
        await cancelSignIn()
        let (session, status) = try await clearSession(clientID: clientID, forget: false)
        return (status, await revoke(session))
    }

    public func forget(clientID: String) async throws -> (status: ChatGPTPlanAccountStatus, revokedRemotely: Bool) {
        await cancelSignIn()
        let (session, status) = try await clearSession(clientID: clientID, forget: true)
        return (status, await revoke(session))
    }

    private func clearSession(clientID: String, forget: Bool) async throws -> (ChatGPTPlanSession?, ChatGPTPlanAccountStatus) {
        let lock = try await ChatGPTPlanArchiveLock.acquire(lockURL)
        defer { withExtendedLifetime(lock) {} }
        guard var archive = try await read(),
              let index = archive.registrations.firstIndex(where: { $0.clientID == clientID }) else {
            throw AccountError.unknownRegistration
        }
        let session = try await readSession(for: archive.registrations[index])
        try await secrets.delete(sessionKey(clientID))
        if forget { archive.registrations.remove(at: index) }
        if archive.activeClientID == clientID { archive.activeClientID = nil }
        try await save(archive)
        return (session, try await status(of: archive))
    }

    private func revoke(_ session: ChatGPTPlanSession?) async -> Bool {
        guard let session else { return true }
        for delay in [0, 1, 2] {
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try await oauth.revoke(session)
                return true
            } catch is CancellationError { return false }
            catch ChatGPTPlanOAuthError.serviceStatus(let status) where status < 500 { return false }
            catch { continue }
        }
        return false
    }

    private func read() async throws -> Archive? {
        guard let bytes = try await secrets.read(credentialKey) else { return nil }
        guard bytes.count <= Self.maximumArchiveBytes, let archive = try? JSONDecoder().decode(Archive.self, from: bytes),
              archive.registrations.count <= Self.maximumAccounts,
              Set(archive.registrations.map(\.clientID)).count == archive.registrations.count,
              archive.registrations.allSatisfy({ $0.hostID == archive.hostID }),
              archive.activeClientID == nil || archive.registrations.contains(where: { $0.clientID == archive.activeClientID }) else {
            throw AccountError.storageUnavailable
        }
        return archive
    }

    private func status(of archive: Archive) async throws -> ChatGPTPlanAccountStatus {
        var accounts: [ChatGPTPlanAccountStatus.Account] = []
        for registration in archive.registrations {
            let session = try await readSession(for: registration)
            accounts.append(.init(registration: session?.registration ?? registration, isSignedIn: session != nil,
                                  canUsePlan: session?.canUsePlan == true))
        }
        let active = accounts.first { $0.id == archive.activeClientID && $0.isSignedIn }
        return .init(accounts: accounts, activeClientID: active?.id)
    }

    private func sessionKey(_ clientID: String) -> String { credentialKey + "/session/" + clientID }

    private func readSession(for registration: ChatGPTPlanRegistration) async throws -> ChatGPTPlanSession? {
        guard let bytes = try await secrets.read(sessionKey(registration.clientID)) else { return nil }
        guard bytes.count <= Self.maximumSessionBytes, let session = try? JSONDecoder().decode(ChatGPTPlanSession.self, from: bytes),
              session.registration.clientID == registration.clientID, session.registration.subject == registration.subject,
              session.registration.hostID == registration.hostID else { throw AccountError.storageUnavailable }
        return session
    }

    private func saveSession(_ value: ChatGPTPlanSession) async throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Self.maximumSessionBytes else { throw AccountError.storageUnavailable }
        try await secrets.write(data, for: sessionKey(value.registration.clientID))
    }

    private func save(_ archive: Archive) async throws {
        let data = try JSONEncoder().encode(archive)
        guard data.count <= Self.maximumArchiveBytes else { throw AccountError.storageUnavailable }
        try await secrets.write(data, for: credentialKey)
    }
}

private final class ChatGPTPlanArchiveLock: @unchecked Sendable {
    private let descriptor: Int32
    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { _ = flock(descriptor, LOCK_UN); _ = close(descriptor) }

    static func acquire(_ url: URL) async throws -> ChatGPTPlanArchiveLock {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw ChatGPTPlanAccounts.AccountError.storageUnavailable }
        var acquired = false
        defer { if !acquired { _ = close(descriptor) } }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw ChatGPTPlanAccounts.AccountError.storageUnavailable
        }
        let until = ContinuousClock.now.advanced(by: .seconds(25))
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < until else {
                throw ChatGPTPlanAccounts.AccountError.storageUnavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        acquired = true
        return ChatGPTPlanArchiveLock(descriptor)
    }
}
