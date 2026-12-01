import Foundation
import XCTest
@testable import FiliconMCP

private actor AccountTestTokens: MCPTokenReferenceStore {
    private var live: Set<String>
    private var gate: CheckedContinuation<Void, Never>?
    private var pause = false
    private var shouldFail = false
    private var failAfterRemoval = false
    private var referencedExternally = false
    private(set) var entered = false
    init(_ live: Set<String>) { self.live = live }
    func pauseRemoval() { pause = true }
    func isReferencedOutsideAccounts(reference: String) -> Bool { referencedExternally }
    func setFailure(_ value: Bool) { shouldFail = value }
    func setFailureAfterRemoval(_ value: Bool) { failAfterRemoval = value }
    func setExternalReference(_ value: Bool) { referencedExternally = value }
    func remove(reference: String) async throws {
        if pause {
            entered = true
            await withCheckedContinuation { gate = $0 }
        }
        if shouldFail { throw MCPError.unavailable("Injected credential cleanup failure") }
        live.remove(reference)
        if failAfterRemoval { throw MCPError.unavailable("Injected failure after credential removal") }
    }
    func release() { pause = false; gate?.resume(); gate = nil }
    func contains(_ reference: String) -> Bool { live.contains(reference) }
}

private final class ConfigurationAdmissionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false, queued = false
    func arm() { lock.lock(); armed = true; lock.unlock() }
    func observe() { lock.lock(); if armed { queued = true }; lock.unlock() }
    func isQueued() -> Bool { lock.lock(); defer { lock.unlock() }; return queued }
}

final class MCPAccountDurabilityTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "FiliconMCPDurability-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func slot(_ key: String, runtime: String, reference: String) throws -> MCPAccountSlot {
        try .init(accountKey: key, displayName: key, serverIdentifier: runtime, authStatus: .authenticated, tokenReference: reference)
    }

    func testFailedAccountSaveDoesNotDeleteExistingCredential() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:old", "keychain:new"])
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        do { _ = try await library.setAuthentication(serverID: "mail", accountKey: "work", status: .authenticated, tokenReference: "keychain:new"); XCTFail("Persistence must fail") }
        catch {}
        let account = try await library.list().first?.accounts.first
        let oldExists = await tokens.contains("keychain:old")
        XCTAssertEqual(account?.tokenReference, "keychain:old")
        XCTAssertTrue(oldExists)
    }

    func testLogoutPreservesCredentialSharedByAnotherAccount() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:shared"])
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        let accounts = try [slot("work", runtime: "mail-work", reference: "keychain:shared"), slot("home", runtime: "mail-home", reference: "keychain:shared")]
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: accounts)])
        try await library.logout(serverID: "mail", accountKey: "work")
        let result = try await library.list().first?.accounts
        XCTAssertEqual(result?.first(where: { $0.accountKey == "work" })?.authStatus, .signedOut)
        XCTAssertEqual(result?.first(where: { $0.accountKey == "home" })?.tokenReference, "keychain:shared")
        let stillExists = await tokens.contains("keychain:shared")
        XCTAssertTrue(stillExists)
    }

    func testConcurrentPreferencesNeverLeaveRecordPointingAtDeletedCredential() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:old", "keychain:new"])
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        await tokens.pauseRemoval()
        let update = Task { try await library.setAuthentication(serverID: "mail", accountKey: "work", status: .authenticated, tokenReference: "keychain:new") }
        for _ in 0..<500 where !(await tokens.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await tokens.entered else { await tokens.release(); update.cancel(); return XCTFail("Cleanup did not pause") }
        _ = try await library.setPreferences(serverID: "mail", accountKey: "work", enabledTools: nil, disabledTools: ["delete"], customInstructions: "preserve")
        await tokens.release()
        _ = try? await update.value
        let definitions = try await library.list()
        let account = try XCTUnwrap(definitions.first?.accounts.first)
        let referenceExists = await tokens.contains(try XCTUnwrap(account.tokenReference))
        XCTAssertTrue(referenceExists)
        XCTAssertEqual(account.disabledTools, ["delete"])
        XCTAssertEqual(account.customInstructions, "preserve")
    }

    func testSignedOutSlotDoesNotMaterializeStaleAuthorizationHeader() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: AccountTestTokens([]))
        let account = try MCPAccountSlot(accountKey: "work", displayName: "Work", serverIdentifier: "mail-work")
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [account])])
        let config = try MCPServerConfig(identifier: "mail-work", displayName: "Work", transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: ["Authorization": "keychain:old"]))
        let runtimes = try await library.materializeRuntimeConfigs(existingConfigs: [config])
        let runtime = try XCTUnwrap(runtimes.first)
        if case .streamableHTTP(_, let headers) = runtime.transport { XCTAssertNil(headers["Authorization"]) }
        else { XCTFail("Expected HTTP transport") }
    }

    func testAuthenticatedSlotRepairsStaleAuthorizationHeader() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: AccountTestTokens([]))
        let account = try slot("work", runtime: "mail-work", reference: "keychain:new")
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [account])])
        let config = try MCPServerConfig(identifier: "mail-work", displayName: "Work", transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: ["authorization": "keychain:old", "X-Other": "keychain:other"]))
        let runtimes = try await library.materializeRuntimeConfigs(existingConfigs: [config])
        let runtime = try XCTUnwrap(runtimes.first)
        if case .streamableHTTP(_, let headers) = runtime.transport {
            XCTAssertEqual(headers["Authorization"], "keychain:new"); XCTAssertNil(headers["authorization"])
            XCTAssertEqual(headers["X-Other"], "keychain:other")
        } else { XCTFail("Expected HTTP transport") }
    }

    func testAuthenticationCompareAndSwapRejectsChangedSlotWithoutDeletingCredentials() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:old", "keychain:new"])
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        let old = try slot("work", runtime: "mail-work", reference: "keychain:old")
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [old])])
        _ = try await library.setPreferences(serverID: "mail", accountKey: "work", enabledTools: nil, disabledTools: ["delete"], customInstructions: "new preferences")
        do {
            _ = try await library.setAuthentication(serverID: "mail", accountKey: "work", status: .authenticated, tokenReference: "keychain:new", ifUnchanged: old)
            XCTFail("A stale slot must be rejected")
        } catch let error as MCPAccountLifecycleError { XCTAssertEqual(error, .concurrentMutation) }
        let definitions = try await library.list(), oldExists = await tokens.contains("keychain:old"), newExists = await tokens.contains("keychain:new")
        XCTAssertEqual(definitions.first?.accounts.first?.tokenReference, "keychain:old")
        XCTAssertTrue(oldExists); XCTAssertTrue(newExists)
    }

    func testRemovedAccountDoesNotResurrectFromStaleConfigAfterRestart() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "accounts.json"), tokens = AccountTestTokens(["keychain:old"])
        let library = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        let staleConfig = try MCPServerConfig(identifier: "mail-work", displayName: "Work", transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: ["Authorization": "keychain:old"]))
        try await library.removeAccount(serverID: "mail", accountKey: "work")
        let reopened = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        let definitions = try await reopened.reconcile(existingConfigs: [staleConfig])
        XCTAssertFalse(definitions.flatMap(\.accounts).contains(where: { $0.serverIdentifier == "mail-work" }))
        let runtime = try await reopened.materializeRuntimeConfigs(existingConfigs: [staleConfig])
        XCTAssertTrue(runtime.isEmpty)
    }

    func testFailedCleanupPersistsForRetryAfterRestart() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "accounts.json"), tokens = AccountTestTokens(["keychain:old"])
        let library = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        await tokens.setFailure(true)
        try await library.logout(serverID: "mail", accountKey: "work")
        let oldExists = await tokens.contains("keychain:old")
        let saved = try await library.list()
        let pending = try await library.pendingCredentialCleanupCount()
        XCTAssertTrue(oldExists); XCTAssertEqual(saved.first?.accounts.first?.authStatus, .signedOut); XCTAssertEqual(pending, 1)
        let reopened = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        let recovered = try await reopened.pendingCredentialCleanupCount()
        XCTAssertEqual(recovered, 1)
        await tokens.setFailure(false)
        let remaining = try await reopened.retryPendingCredentialCleanup()
        let stillExists = await tokens.contains("keychain:old")
        XCTAssertEqual(remaining, 0); XCTAssertFalse(stillExists)
    }

    func testAmbiguousCleanupCanBeRetriedAfterRestart() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "accounts.json"), tokens = AccountTestTokens(["keychain:old", "keychain:unrelated"])
        let library = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        await tokens.setFailureAfterRemoval(true)
        try await library.logout(serverID: "mail", accountKey: "work")
        let pending = try await library.pendingCredentialCleanupCount(), removed = await tokens.contains("keychain:old")
        XCTAssertEqual(pending, 1); XCTAssertFalse(removed)
        let reopened = MCPAccountLibrary(fileURL: url, tokenStore: tokens)
        await tokens.setFailureAfterRemoval(false)
        let remaining = try await reopened.retryPendingCredentialCleanup(), unrelated = await tokens.contains("keychain:unrelated")
        XCTAssertEqual(remaining, 0); XCTAssertTrue(unrelated)
    }

    func testLegacySchemasUpgradeWithoutLosingAccount() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let definitions = try [MCPServerDefinition(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])]
        let encoded = try JSONEncoder().encode(definitions)
        for wrapped in [false, true] {
            let url = root.appending(path: "accounts-\(wrapped).json")
            let contents: Data
            if wrapped {
                let object = try JSONSerialization.jsonObject(with: encoded)
                contents = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "definitions": object])
            } else { contents = encoded }
            try contents.write(to: url)
            let library = MCPAccountLibrary(fileURL: url, tokenStore: AccountTestTokens(["keychain:old"]))
            let loaded = try await library.list()
            XCTAssertEqual(loaded, definitions)
            try await library.replace(loaded)
            let upgraded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual(upgraded["schemaVersion"] as? Int, 2)
            let reopened = MCPAccountLibrary(fileURL: url, tokenStore: AccountTestTokens(["keychain:old"]))
            let restored = try await reopened.list()
            XCTAssertEqual(restored, definitions)
        }
    }

    func testExternalReferenceDefersCleanupUntilItIsRemoved() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:old"]), library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        await tokens.setExternalReference(true)
        try await library.logout(serverID: "mail", accountKey: "work")
        let oldExists = await tokens.contains("keychain:old"), pending = try await library.pendingCredentialCleanupCount()
        XCTAssertTrue(oldExists); XCTAssertEqual(pending, 1)
        await tokens.setExternalReference(false)
        let remaining = try await library.retryPendingCredentialCleanup()
        let stillExists = await tokens.contains("keychain:old")
        XCTAssertEqual(remaining, 0); XCTAssertFalse(stillExists)
    }

    func testRetiringCredentialCannotBeReusedDuringCleanup() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let tokens = AccountTestTokens(["keychain:old"]), library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: tokens)
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        await tokens.pauseRemoval()
        let logout = Task { try await library.logout(serverID: "mail", accountKey: "work") }
        for _ in 0..<500 where !(await tokens.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await tokens.entered else { await tokens.release(); logout.cancel(); return XCTFail("Cleanup did not pause") }
        do { _ = try await library.setAuthentication(serverID: "mail", accountKey: "work", status: .authenticated, tokenReference: "keychain:old"); XCTFail("Retiring reference must not be reused") }
        catch let error as MCPAccountLifecycleError { XCTAssertEqual(error, .credentialCleanupPending) }
        await tokens.release(); try await logout.value
        let saved = try await library.list()
        XCTAssertEqual(saved.first?.accounts.first?.authStatus, .signedOut)
    }

    func testExplicitRecreationAllowsRemovedRuntimeWithoutOldCredential() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = MCPAccountLibrary(fileURL: root.appending(path: "accounts.json"), tokenStore: AccountTestTokens(["keychain:old"]))
        try await library.replace([try .init(id: "mail", displayName: "Mail", accounts: [slot("work", runtime: "mail-work", reference: "keychain:old")])])
        try await library.removeAccount(serverID: "mail", accountKey: "work")
        let config = try MCPServerConfig(identifier: "mail-work", displayName: "New", transport: .streamableHTTP(url: URL(string: "https://example.test/new")!, headerReferences: [:]))
        try await library.allowExplicitServerRecreation(identifier: "mail-work")
        let definitions = try await library.reconcile(existingConfigs: [config])
        let account = try XCTUnwrap(definitions.flatMap(\.accounts).first(where: { $0.serverIdentifier == "mail-work" }))
        XCTAssertEqual(account.authStatus, .signedOut); XCTAssertNil(account.tokenReference)
    }

    func testConfigurationReferenceProtectsCredentialAndConcurrentReuseIsRejected() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let probe = ConfigurationAdmissionProbe()
        let configStore = MCPConfigurationStore(url: root.appending(path: "configs.json"), mutationQueued: { probe.observe() })
        let tokens = AccountTestTokens(["keychain:old"])
        let config = try MCPServerConfig(identifier: "shared", displayName: "Shared", transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: ["X-Other": "keychain:old"]))
        try await configStore.save([config])
        let removed = try await configStore.removeCredentialIfUnreferenced("keychain:old") { try await tokens.remove(reference: "keychain:old") }
        XCTAssertFalse(removed)
        let stillExists = await tokens.contains("keychain:old")
        XCTAssertTrue(stillExists)

        try await configStore.save([])
        await tokens.pauseRemoval()
        let cleanup = Task { try await configStore.removeCredentialIfUnreferenced("keychain:old") { try await tokens.remove(reference: "keychain:old") } }
        for _ in 0..<500 where !(await tokens.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await tokens.entered else { await tokens.release(); cleanup.cancel(); return XCTFail("Cleanup did not start") }
        probe.arm()
        let save = Task { try await configStore.save([config]) }
        for _ in 0..<500 where !probe.isQueued() { try await Task.sleep(for: .milliseconds(10)) }
        guard probe.isQueued() else { await tokens.release(); cleanup.cancel(); save.cancel(); return XCTFail("Save did not reach the gate") }
        await tokens.release()
        let cleanupSucceeded = try await cleanup.value
        XCTAssertTrue(cleanupSucceeded)
        do { try await save.value; XCTFail("A save waiting across credential removal must be rejected") }
        catch let error as MCPAccountLifecycleError { XCTAssertEqual(error, .concurrentMutation) }
        let saved = try await configStore.load()
        XCTAssertTrue(saved.isEmpty)
    }

    func testAmbiguousCredentialDeletionInvalidatesQueuedConfigWrite() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let probe = ConfigurationAdmissionProbe()
        let configStore = MCPConfigurationStore(url: root.appending(path: "configs.json"), mutationQueued: { probe.observe() })
        let tokens = AccountTestTokens(["keychain:old"])
        let config = try MCPServerConfig(identifier: "shared", displayName: "Shared", transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: ["Authorization": "keychain:old"]))
        try await configStore.save([])
        await tokens.pauseRemoval(); await tokens.setFailureAfterRemoval(true)
        let cleanup = Task { try await configStore.removeCredentialIfUnreferenced("keychain:old") { try await tokens.remove(reference: "keychain:old") } }
        for _ in 0..<500 where !(await tokens.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await tokens.entered else { await tokens.release(); cleanup.cancel(); return XCTFail("Cleanup did not start") }
        probe.arm()
        let save = Task { try await configStore.save([config]) }
        for _ in 0..<500 where !probe.isQueued() { try await Task.sleep(for: .milliseconds(10)) }
        guard probe.isQueued() else { await tokens.release(); cleanup.cancel(); save.cancel(); return XCTFail("Save did not reach the gate") }
        await tokens.release()
        do { _ = try await cleanup.value; XCTFail("Injected failure must be reported") } catch {}
        do { try await save.value; XCTFail("A save queued across ambiguous removal must be rejected") }
        catch let error as MCPAccountLifecycleError { XCTAssertEqual(error, .concurrentMutation) }
        let saved = try await configStore.load(), stillExists = await tokens.contains("keychain:old")
        XCTAssertTrue(saved.isEmpty); XCTAssertFalse(stillExists)
    }
}
