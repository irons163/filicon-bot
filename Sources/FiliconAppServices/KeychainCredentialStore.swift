import Foundation
import Dispatch
import Security
import CryptoKit
import LocalAuthentication
import FiliconDomain
import FiliconProviderKit

public struct CredentialRef: Hashable, Sendable {
    public let providerID: ProviderID
    public let account: String
    public init(providerID: ProviderID, account: String = "default") { self.providerID = providerID; self.account = account }
}

public enum CredentialStoreError: LocalizedError, ProviderCredentialFailure, Equatable {
    case osStatus(OSStatus)
    case authorizationRequired
    case authorizationInProgress
    case authorizationNeededForFutureRequests
    case cloudCredentialChanged
    case invalidCloudBinding
    public var providerCredentialIssue: ProviderCredentialIssue? {
        switch self {
        case .authorizationRequired: .keychainPermissionRequired
        case .authorizationInProgress: .keychainAuthorizationInProgress
        default: nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .osStatus(let status): "Keychain error \(status)."
        case .authorizationRequired: ProviderCredentialIssue.keychainPermissionRequired.message
        case .authorizationInProgress: ProviderCredentialIssue.keychainAuthorizationInProgress.message
        case .authorizationNeededForFutureRequests: "Choose Always Allow in the macOS prompt to use this saved key for later requests."
        case .cloudCredentialChanged: "The cloud credential changed. Review the saved run before resuming it."
        case .invalidCloudBinding: "The cloud credential binding is invalid."
        }
    }
}

/// The file-based macOS keychain can ignore per-query authentication settings.
/// Serialize changes to the process UI flag and keep silent callers from
/// waiting behind an explicit SecurityAgent prompt.
private final class KeychainInteractionGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var busy = false
    private var allowsPrompt = false

    func perform<Result>(allowingInteraction: Bool, _ operation: () throws -> Result) throws -> Result {
        condition.lock()
        while busy && !allowsPrompt { condition.wait() }
        if busy {
            condition.unlock()
            throw CredentialStoreError.authorizationInProgress
        }
        busy = true
        allowsPrompt = allowingInteraction
        condition.unlock()
        defer {
            condition.lock()
            busy = false
            allowsPrompt = false
            condition.broadcast()
            condition.unlock()
        }
        if allowingInteraction { return try operation() }

        var previous = DarwinBoolean(false)
        let readStatus = SecKeychainGetUserInteractionAllowed(&previous)
        guard readStatus == errSecSuccess else { throw CredentialStoreError.osStatus(readStatus) }
        guard previous.boolValue else { return try operation() }
        let status = SecKeychainSetUserInteractionAllowed(false)
        guard status == errSecSuccess else { throw CredentialStoreError.osStatus(status) }
        defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try operation()
    }
}

public actor KeychainCredentialStore {
    private static let interactionGate = KeychainInteractionGate()
    private static let authorizationQueue = DispatchQueue(label: "Filicon.KeychainAuthorization", qos: .userInitiated, attributes: .concurrent)
    private static let providerReadQueue = DispatchQueue(label: "Filicon.KeychainProviderReads", qos: .userInitiated)
    private nonisolated let storeExecutor = DispatchSerialQueue(label: "Filicon.KeychainStore")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { storeExecutor.asUnownedSerialExecutor() }
    private let service: String
    public init(service: String = "com.filicon.app.provider") { self.service = service }

    public func set(_ secret: String, for ref: CredentialRef) throws {
        let account = Self.key(ref)
        try Self.write(secret, service: service, account: account)
    }

    /// A managed cloud credential write changes the binding even when the
    /// supplied secret is later restored to its previous value.
    public func setCloudCredential(_ secret: String, for ref: CredentialRef) throws {
        let revision = Data(UUID().uuidString.utf8)
        try Self.write(secret, service: service, account: Self.key(ref), cloudRevision: revision)
    }

    /// The keyed digest reveals neither the credential nor an unkeyed hash of
    /// it. The random digest key remains in Keychain, separate from the item.
    public func cloudCredentialBinding(for ref: CredentialRef) throws -> String {
        try Self.interactionGate.perform(allowingInteraction: false) {
            let (secret, revision) = try readCloudCredential(for: ref)
            return try makeCloudBinding(secret: secret, revision: revision)
        }
    }

    public func cloudCredentialValue(for ref: CredentialRef, expectedBinding: String) throws -> String {
        try Self.interactionGate.perform(allowingInteraction: false) {
            let (secret, revision) = try readCloudCredential(for: ref)
            guard try makeCloudBinding(secret: secret, revision: revision) == expectedBinding else {
                throw CredentialStoreError.cloudCredentialChanged
            }
            guard let value = String(data: secret, encoding: .utf8) else { throw CredentialStoreError.invalidCloudBinding }
            return value
        }
    }

    /// Used only by the host secure-input commit gate, never by a model tool.
    /// The closure is synchronous so destination/lifetime validation stays held
    /// across the Security framework call. It returns no credential material.
    public nonisolated func secretRequestWriter() -> AgentSecretSubmission.Writer {
        let service = service
        return { value, reference in
            try Self.write(value.rawValue, service: service,
                           account: "\(reference.providerID.rawValue):\(reference.account)", noninteractive: true)
        }
    }

    private nonisolated static func write(_ secret: String, service: String, account: String,
                                          noninteractive: Bool = false, cloudRevision: Data? = nil) throws {
        try interactionGate.perform(allowingInteraction: !noninteractive) {
            try writeItem(secret, service: service, account: account, noninteractive: noninteractive, cloudRevision: cloudRevision)
        }
    }

    private nonisolated static func writeItem(_ secret: String, service: String, account: String,
                                              noninteractive: Bool, cloudRevision: Data?) throws {
        var base = itemQuery(service: service, account: account)
        if noninteractive { setNoninteractiveContext(in: &base) }
        var attributes: [String: Any] = [
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        if let cloudRevision { attributes[kSecAttrGeneric as String] = cloudRevision }
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw CredentialStoreError.osStatus(updateStatus) }
        var add = base
        attributes.forEach { add[$0.key] = $0.value }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialStoreError.osStatus(status) }
    }

    public func value(for ref: CredentialRef, allowingInteraction: Bool = true) throws -> String {
        try Self.interactionGate.perform(allowingInteraction: allowingInteraction) {
            try Self.readItem(ref, service: service, allowingInteraction: allowingInteraction)
        }
    }

    /// Background reads reach the interaction gate even when a save is waiting for SecurityAgent.
    public nonisolated func providerAPIKey(for ref: CredentialRef) async throws -> String {
        let service = service
        try Task.checkCancellation()
        let key = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            Self.providerReadQueue.async {
                continuation.resume(with: Result {
                    do {
                        return try Self.interactionGate.perform(allowingInteraction: false) {
                            try Self.readItem(ref, service: service, allowingInteraction: false)
                        }
                    } catch CredentialStoreError.osStatus(let status) where status == errSecAuthFailed || status == errSecInteractionNotAllowed {
                        throw CredentialStoreError.authorizationRequired
                    }
                })
            }
        }
        try Task.checkCancellation()
        return key
    }

    /// Only an explicit Settings action opts into SecurityAgent. The contents
    /// of the item are discarded, and the final check uses the same access as
    /// later background requests. No one-time approval is cached by Filicon.
    public nonisolated func authorizeProviderAPIKey(for ref: CredentialRef) async throws {
        let service = service
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.authorizationQueue.async {
                do {
                    try Self.interactionGate.perform(allowingInteraction: true) {
                        _ = try Self.readItem(ref, service: service, allowingInteraction: true)
                    }
                    continuation.resume()
                } catch CredentialStoreError.osStatus(errSecUserCanceled) {
                    continuation.resume(throwing: CancellationError())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try Task.checkCancellation()
        do { _ = try await providerAPIKey(for: ref) }
        catch CredentialStoreError.authorizationRequired { throw CredentialStoreError.authorizationNeededForFutureRequests }
    }

    private nonisolated static func readItem(_ ref: CredentialRef, service: String, allowingInteraction: Bool) throws -> String {
        var query = itemQuery(service: service, account: key(ref))
        if !allowingInteraction { setNoninteractiveContext(in: &query) }
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw ProviderError.missingCredential(ref.providerID) }
        guard status == errSecSuccess, let data = result as? Data, let secret = String(data: data, encoding: .utf8) else { throw CredentialStoreError.osStatus(status) }
        return secret
    }

    public func contains(_ ref: CredentialRef) -> Bool { (try? value(for: ref, allowingInteraction: false)) != nil }
    public func remove(_ ref: CredentialRef) throws {
        try Self.interactionGate.perform(allowingInteraction: false) {
            var query = Self.itemQuery(service: service, account: Self.key(ref))
            Self.setNoninteractiveContext(in: &query)
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialStoreError.osStatus(status) }
        }
    }
    private nonisolated static func key(_ ref: CredentialRef) -> String { "\(ref.providerID.rawValue):\(ref.account)" }

    private nonisolated static func itemQuery(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private nonisolated static func setNoninteractiveContext(in query: inout [String: Any]) {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
    }

    private func readCloudCredential(for ref: CredentialRef) throws -> (Data, Data?) {
        var query = Self.itemQuery(service: service, account: Self.key(ref))
        Self.setNoninteractiveContext(in: &query)
        query[kSecReturnData as String] = true; query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw ProviderError.missingCredential(ref.providerID) }
        guard status == errSecSuccess else { throw CredentialStoreError.osStatus(status) }
        guard let attributes = result as? [String: Any], let secret = attributes[kSecValueData as String] as? Data else {
            throw CredentialStoreError.invalidCloudBinding
        }
        let revision = attributes[kSecAttrGeneric as String] as? Data
        if let revision, revision.count > 256 { throw CredentialStoreError.invalidCloudBinding }
        return (secret, revision)
    }

    private func makeCloudBinding(secret: Data, revision: Data?) throws -> String {
        let key = SymmetricKey(data: try cloudBindingKey())
        var message = Data([revision == nil ? 0 : 1])
        let length = UInt64(revision?.count ?? 0).bigEndian
        withUnsafeBytes(of: length) { message.append(contentsOf: $0) }
        if let revision { message.append(revision) }
        message.append(secret)
        return HMAC<SHA256>.authenticationCode(for: message, using: key).map { String(format: "%02x", $0) }.joined()
    }

    private func cloudBindingKey() throws -> Data {
        let bindingService = service + ".cloud-binding"
        let context = LAContext()
        context.interactionNotAllowed = true
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: bindingService,
            kSecAttrAccount as String: "hmac-v1"]
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess {
            guard let bytes = result as? Data, bytes.count == 32 else { throw CredentialStoreError.invalidCloudBinding }
            return bytes
        }
        guard status == errSecItemNotFound else { throw CredentialStoreError.osStatus(status) }
        var bytes = Data(count: 32)
        let randomStatus = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard randomStatus == errSecSuccess else { throw CredentialStoreError.osStatus(randomStatus) }
        var add = base
        add[kSecValueData as String] = bytes
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess { return bytes }
        guard addStatus == errSecDuplicateItem else { throw CredentialStoreError.osStatus(addStatus) }
        result = nil
        let retry = SecItemCopyMatching(query as CFDictionary, &result)
        guard retry == errSecSuccess else { throw CredentialStoreError.osStatus(retry) }
        guard let existing = result as? Data, existing.count == 32 else { throw CredentialStoreError.invalidCloudBinding }
        return existing
    }
}
