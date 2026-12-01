import Foundation
import FiliconAccount

/// Stored only on targets whose match requires the signed-in Teams user.
/// This is a correlation record, not a bearer credential.
struct AutomationTeamsIdentitySnapshot: Codable, Hashable, Sendable {
    let accountID: String
    let tenantID: UUID
    let userID: UUID
    let leaseID: UUID
}

/// Non-secret comparison data from a live Teams authorization. A later login
/// for the same tenant and user cannot stand in for the original lease.
struct AutomationTeamsRecoveryIdentity: Codable, Equatable, Sendable {
    let snapshot: AutomationTeamsIdentitySnapshot
    let expiresAt: Date

    func commit(accountID: String, lease: MicrosoftTeamsIdentityLease, operation: () throws -> Void) throws {
        guard snapshot.accountID == accountID, snapshot.leaseID == lease.id else {
            throw MicrosoftTeamsIdentityError.authorizationRejected
        }
        try lease.commit(accountID: accountID, tenantID: snapshot.tenantID, userID: snapshot.userID,
                         expirationLimit: expiresAt, operation: operation)
    }
}

/// A verified ingress event bound to the currently signed-in Microsoft user.
/// Neither event JSON nor the route signature can construct this value alone.
public final class AutomationTeamsEventAuthorization: @unchecked Sendable {
    let authority: AutomationIngressAuthority
    let event: AutomationEvent
    let snapshot: AutomationTeamsIdentitySnapshot
    let identityLease: MicrosoftTeamsIdentityLease

    fileprivate init(authority: AutomationIngressAuthority, event: AutomationEvent, snapshot: AutomationTeamsIdentitySnapshot,
                     identityLease: MicrosoftTeamsIdentityLease) {
        self.authority = authority; self.event = event; self.snapshot = snapshot; self.identityLease = identityLease
    }

    /// The caller already holds the route fence for the exact event.
    func recoveryIdentity(expirationLimit: Date? = nil) throws -> AutomationTeamsRecoveryIdentity {
        var result: AutomationTeamsRecoveryIdentity?
        try identityLease.commitWithExpiry(accountID: snapshot.accountID, tenantID: snapshot.tenantID,
                                           userID: snapshot.userID, expirationLimit: expirationLimit) {
            result = .init(snapshot: snapshot, expiresAt: $0)
        }
        guard let result else { throw MicrosoftTeamsIdentityError.authorizationRejected }
        return result
    }

    /// Call within the original route fence before writing or starting work.
    public func commit(event: AutomationEvent, accountID: String, operation: () throws -> Void) throws {
        guard self.event == event, snapshot.accountID == accountID else { throw MicrosoftTeamsIdentityError.authorizationRejected }
        try identityLease.commit(accountID: accountID, tenantID: snapshot.tenantID, userID: snapshot.userID, operation: operation)
    }
}

extension AutomationIngressAuthority {
    /// Binds the signed Teams envelope to a separate Graph-verified identity.
    /// The host must independently fence the actual Filicon account lifecycle.
    public func authorizeTeamsEvent(_ admission: AutomationIngressAdmission, event: AutomationEvent,
                                    accountID: String, identity: MicrosoftTeamsVerifiedIdentity,
                                    identityLease: MicrosoftTeamsIdentityLease) throws -> AutomationTeamsEventAuthorization {
        guard admission.provider == .microsoftTeams, event.kind == "microsoftTeams",
              identity.accountID == accountID,
              let payload = try JSONSerialization.jsonObject(with: event.payloadJSON) as? [String: Any],
              payload["supportedEvent"] as? Bool == true,
              let raw = payload["raw"] as? [String: Any],
              let sender = raw["from"] as? [String: Any],
              let userText = sender["aadObjectId"] as? String,
              let user = TeamsAutomationTrigger.canonicalUUID(userText).flatMap(UUID.init(uuidString:)),
              let tenantText = payload["tenantId"] as? String,
              let tenant = TeamsAutomationTrigger.canonicalUUID(tenantText).flatMap(UUID.init(uuidString:)),
              tenant == identity.tenantID, user == identity.userID else {
            throw MicrosoftTeamsIdentityError.authorizationRejected
        }
        let snapshot = AutomationTeamsIdentitySnapshot(accountID: accountID, tenantID: tenant,
                                                       userID: user, leaseID: identityLease.id)
        try commit(admission, event: event) {
            try identityLease.commit(accountID: accountID, tenantID: tenant, userID: user) {}
        }
        return .init(authority: self, event: event, snapshot: snapshot, identityLease: identityLease)
    }
}
