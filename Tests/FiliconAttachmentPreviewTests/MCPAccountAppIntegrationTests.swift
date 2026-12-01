import AppKit
import Foundation
import SwiftUI
import Testing
import Vision
@testable import Filicon
import FiliconAppServices
import FiliconDomain
import FiliconMCP

private struct FixedMCPOAuthTransport: MCPOAuthTokenTransport {
    let body: Data

    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        MCPOAuthHTTPResponse(statusCode: 200, finalURL: expectedEndpoint, body: body)
    }
}

private actor RotatingMCPOAuthAppTransport: MCPOAuthTokenTransport {
    private var responses = [
        #"{"access_token":"synthetic-access-old","refresh_token":"synthetic-refresh-old","token_type":"Bearer"}"#,
        #"{"access_token":"synthetic-access-new","refresh_token":"synthetic-refresh-new","token_type":"Bearer","expires_in":3600}"#,
    ]
    private(set) var requests: [URLRequest] = []
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw MCPOAuthFlowError.transport }
        return .init(statusCode: 200, finalURL: expectedEndpoint, body: Data(responses.removeFirst().utf8))
    }
}

private actor GmailFixtureConnection: MCPConnection {
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] { [] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { .init(content: []) }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async {}
}

private actor GmailFixtureFactory: MCPConnectionFactory {
    private(set) var endpoints: [URL] = []
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        if case .streamableHTTP(let url, _) = config.transport { endpoints.append(url) }
        return GmailFixtureConnection()
    }
}

private actor CatalogChangeConnection: MCPConnectionRetirementObserving {
    let fence = MCPReplyFence()
    let name: String
    init(_ name: String) { self.name = name }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] {
        [.init(serverIdentifier: "fixture", name: name, description: nil, inputSchema: .object([:]))]
    }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { .init(content: []) }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func retirementFence() async -> MCPReplyFence? { fence }
    func retire() { fence.invalidate() }
    func close() async {}
}

private actor CatalogChangeFactory: MCPConnectionFactory {
    var connections: [CatalogChangeConnection]
    init(_ connections: [CatalogChangeConnection]) { self.connections = connections }
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        guard !connections.isEmpty else { throw MCPError.unavailable("No fixture connection") }
        return connections.removeFirst()
    }
}

@MainActor private final class GmailBrowserCapture {
    var urls: [URL] = []
    var authenticationFinished = false
}

private actor MCPOAuthHandoffGate {
    private(set) var entered = false
    private var open = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        if !open { await withCheckedContinuation { waiter = $0 } }
    }
    func release() { open = true; waiter?.resume(); waiter = nil }
}

@Suite("MCP multi-account app integration")
struct MCPAccountAppIntegrationTests {
    @Test(arguments: ["cancel", "delete", "logout"])
    @MainActor func revokedOAuthDoesNotOpenBrowserAfterPreparation(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-mcp-oauth-handoff-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = GmailBrowserCapture(), gate = MCPOAuthHandoffGate(), factory = GmailFixtureFactory()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthBrowserOpener: { url in capture.urls.append(url); return true },
            mcpOAuthBeforeBrowserHandoff: { await gate.wait() }, mcpConnectionFactoryOverride: factory)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://example.test/mcp")
        let serverID = try #require(model.mcpConfigs.first?.id)
        let authentication = Task { @MainActor in
            await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
                authorizationEndpoint: "https://auth.example.test/authorize", tokenEndpoint: "https://auth.example.test/token",
                clientID: "fixture", scopes: "", audience: "")
        }
        defer { authentication.cancel(); Task { await gate.release() } }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered)
        switch mode {
        case "cancel": authentication.cancel()
        case "delete": await model.deleteMCPServer(id: serverID)
        default: await model.logoutMCPAccount(serverID: "mail", accountKey: "default")
        }
        await gate.release()
        await authentication.value
        #expect(capture.urls.isEmpty, "A revoked authorization must not reach the browser")
        #expect(model.mcpOAuthInProgressSlotIDs.isEmpty)
        #expect(model.mcpAccountDefinitions.first?.accounts.first?.tokenReference == nil)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func cancellingOAuthTaskClosesCallbackAndFinishesWithoutAnotherAccountAction() async throws {
        let root = TestScratch.directory.appending(path: "filicon-mcp-oauth-task-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = GmailBrowserCapture(), factory = GmailFixtureFactory()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthBrowserOpener: { url in capture.urls.append(url); return true }, mcpConnectionFactoryOverride: factory)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://example.test/mcp")
        let authentication = Task { @MainActor in
            await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
                authorizationEndpoint: "https://auth.example.test/authorize", tokenEndpoint: "https://auth.example.test/token",
                clientID: "fixture", scopes: "", audience: "")
            capture.authenticationFinished = true
        }
        defer { authentication.cancel() }
        for _ in 0..<500 {
            if !capture.urls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorizationURL = try #require(capture.urls.first)
        authentication.cancel()
        for _ in 0..<200 {
            if capture.authenticationFinished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let finishedAfterCancellation = capture.authenticationFinished
        if !finishedAfterCancellation { await model.logoutMCPAccount(serverID: "mail", accountKey: "default") }
        await authentication.value
        #expect(finishedAfterCancellation, "Cancelling the task must not wait for the ten-minute callback timeout")
        #expect(model.mcpOAuthInProgressSlotIDs.isEmpty)
        #expect(model.mcpAccountDefinitions.first?.accounts.first?.tokenReference == nil)
        let callback = try #require(Self.oauthCallback(from: authorizationURL))
        do {
            var request = URLRequest(url: callback); request.timeoutInterval = 1
            _ = try await URLSession.shared.data(for: request)
            Issue.record("The cancelled callback listener must be closed")
        } catch { }
    }
    @Test @MainActor func catalogUpdatesAfterBackgroundRetirement() async throws {
        let root = TestScratch.directory.appending(path: "filicon-mcp-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = CatalogChangeConnection("old"), fresh = CatalogChangeConnection("new")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpConnectionFactoryOverride: CatalogChangeFactory([old, fresh]))
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: "https://fixture.example/mcp")
        #expect(model.mcpCatalog.tools.map(\.name) == ["old"])
        let version = try #require(model.mcpCatalog.configurationVersions["fixture"])
        await old.retire()
        for _ in 0..<300 {
            if model.mcpCatalog.tools.map(\.name) == ["new"] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.mcpCatalog.tools.map(\.name) == ["new"])
        #expect(model.mcpCatalog.configurationVersions["fixture"] != version)
        if let id = model.mcpConfigs.first?.id { await model.deleteMCPServer(id: id) }
    }
    @Test(arguments: ["en", "zh-Hant", "ja"], [380.0, 650.0]) @MainActor func gmailSetupRendersInMCPWorkspace(language: String, width: Double) async throws {
        let root = TestScratch.directory.appending(path: "filicon-gmail-render-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        try await withUIAsyncRenderTurn(language: language) {
            let content = Form { MCPAccountsView() }
                .environmentObject(model).environment(\.locale, Locale(identifier: language))
                .formStyle(.grouped).frame(width: width, height: 650)
            let host = NSHostingView(rootView: content)
            host.appearance = NSAppearance(named: .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 650),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            #expect(image.width >= Int(width)); #expect(image.height >= 650)
            if language == "en" {
                let recognition = VNRecognizeTextRequest()
                recognition.recognitionLevel = .accurate; recognition.recognitionLanguages = ["en-US"]
                recognition.customWords = ["OAuth"]
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Gmail")); #expect(text.contains("OAuth"))
                #expect(text.lowercased().contains("developer preview"), "English setup heading must be rendered: \(text)")
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_GMAIL_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "gmail-\(language)-\(Int(width)).png"))
            }
        }
    }
    @Test(arguments: [false, true]) @MainActor func gmailSetupUsesExactGoogleEndpointAndSelectedScopes(allowDrafts: Bool) async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-gmail-preview-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.gmail.\(UUID().uuidString)")
        let transport = RotatingMCPOAuthAppTransport(), factory = GmailFixtureFactory(), browser = GmailBrowserCapture()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthTransport: transport, mcpOAuthBrowserOpener: { url in
                browser.urls.append(url)
                guard let callback = Self.oauthCallback(from: url) else { return false }
                Task { _ = try? await URLSession.shared.data(from: callback) }
                return true
            }, credentialStoreOverride: credentials, mcpConnectionFactoryOverride: factory)
        await model.connectGmailMCP(clientID: "synthetic-desktop-client", allowDrafts: allowDrafts)
        let config = try #require(model.mcpConfigs.first)
        #expect(config.identifier.hasPrefix("gmail-"))
        if case .streamableHTTP(let url, _) = config.transport { #expect(url == GmailMCPSetup.serverEndpoint) }
        else { Issue.record("Expected Gmail HTTP transport") }
        let slot = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        let reference = try #require(slot.tokenReference)
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        #expect(slot.authStatus == .authenticated)
        #expect(try await model.mcpCredentialStore.authorization(reference: reference, resourceEndpoint: GmailMCPSetup.serverEndpoint) == "Bearer synthetic-access-old")
        let authorization = try #require(browser.urls.first)
        let items = try #require(URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems)
        let parameters = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
        #expect(authorization.host == "accounts.google.com")
        #expect(parameters["access_type"] == "offline"); #expect(parameters["prompt"] == "consent")
        #expect(Set((parameters["scope"] ?? "").split(separator: " ").map(String.init)) == Set(allowDrafts ? [GmailMCPSetup.readScope, GmailMCPSetup.composeScope] : [GmailMCPSetup.readScope]))
        #expect(await factory.endpoints.allSatisfy { $0 == GmailMCPSetup.serverEndpoint })
        let requests = await transport.requests
        #expect(requests.count == 1); #expect(requests.first?.url == URL(string: "https://oauth2.googleapis.com/token"))
    }

    @Test @MainActor func invalidGmailClientDoesNotCreateServerOrOpenBrowser() async throws {
        let root = TestScratch.directory.appending(path: "filicon-gmail-invalid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = GmailBrowserCapture(), factory = GmailFixtureFactory()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthBrowserOpener: { url in browser.urls.append(url); return false }, mcpConnectionFactoryOverride: factory)
        await model.connectGmailMCP(clientID: "  ", allowDrafts: false)
        #expect(model.mcpConfigs.isEmpty); #expect(model.mcpAccountDefinitions.isEmpty)
        #expect(browser.urls.isEmpty); #expect(await factory.endpoints.isEmpty)
        #expect(model.errorMessage != nil)
    }

    @Test @MainActor func gmailSetupDoesNotReplaceExistingServer() async throws {
        let root = TestScratch.directory.appending(path: "filicon-gmail-existing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.gmail.\(UUID().uuidString)")
        let transport = RotatingMCPOAuthAppTransport(), factory = GmailFixtureFactory()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthTransport: transport, mcpOAuthBrowserOpener: { url in
                guard let callback = Self.oauthCallback(from: url) else { return false }
                Task { _ = try? await URLSession.shared.data(from: callback) }
                return true
            }, credentialStoreOverride: credentials, mcpConnectionFactoryOverride: factory)
        await model.addMCPHTTPServer(identifier: "gmail", displayName: "Existing", endpoint: "https://127.0.0.1:9/original")
        let existing = try #require(model.mcpConfigs.first)
        await model.connectGmailMCP(clientID: "synthetic-client", allowDrafts: false)
        #expect(model.mcpConfigs.contains(existing)); #expect(model.mcpConfigs.count == 2)
        let added = try #require(model.mcpAccountDefinitions.first(where: { $0.id.hasPrefix("gmail-") })?.accounts.first)
        let reference = try #require(added.tokenReference)
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        #expect(added.authStatus == .authenticated)
    }
    @Test(.timeLimit(.minutes(1))) @MainActor func oauthCannotCommitAfterServerEndpointChanges() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-endpoint-change-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.mcp.\(UUID().uuidString)")
        let transport = OAuthAppPausedTransport()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpOAuthTransport: transport, mcpOAuthBrowserOpener: { url in
            guard let callback = Self.oauthCallback(from: url) else { return false }
            Task { _ = try? await URLSession.shared.data(from: callback) }
            return true
        }, credentialStoreOverride: credentials)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://127.0.0.1:9/mcp")
        let original = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        let auth = Task { @MainActor in
            await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
                authorizationEndpoint: "https://auth.example.test/authorize", tokenEndpoint: "https://auth.example.test/token",
                clientID: "public-client", scopes: "", audience: "")
        }
        defer { auth.cancel(); Task { await transport.release() } }
        for _ in 0..<500 where !(await transport.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.entered)
        let attempt = try #require(model.mcpOAuthAttemptIDs[original.id])
        let reference = "keychain:account.\(original.id.uuidString.lowercased()).authorization.\(attempt.uuidString.lowercased())"
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        let index = try #require(model.mcpConfigs.firstIndex(where: { $0.identifier == original.serverIdentifier }))
        model.mcpConfigs[index].transport = .streamableHTTP(url: URL(string: "https://127.0.0.1:8/other")!, headerReferences: [:])
        await transport.release()
        await auth.value
        let current = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        #expect(current.authStatus != .authenticated)
        #expect(current.tokenReference == nil)
        #expect(!(await credentials.contains(credential)))
    }
    @Test @MainActor func oauthRefreshPersistsRotationAndLogoutRemovesCredential() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-refresh-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.mcp.\(UUID().uuidString)")
        let transport = RotatingMCPOAuthAppTransport()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthTransport: transport, mcpOAuthBrowserOpener: { url in
                guard let callback = Self.oauthCallback(from: url) else { return false }
                Task { _ = try? await URLSession.shared.data(from: callback) }
                return true
            }, credentialStoreOverride: credentials)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://127.0.0.1:9/mcp")
        await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
            authorizationEndpoint: "https://auth.example.test/authorize", tokenEndpoint: "https://auth.example.test/token",
            clientID: "public-client", scopes: "", audience: "")
        let slot = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        let reference = try #require(slot.tokenReference)
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        let refreshed = try await model.mcpCredentialStore.refresh(reference: reference, resourceEndpoint: URL(string: "https://127.0.0.1:9/mcp")!, rejectedAuthorization: "Bearer synthetic-access-old")
        #expect(refreshed == "Bearer synthetic-access-new")
        #expect(try await model.mcpCredentialStore.authorization(reference: reference, resourceEndpoint: URL(string: "https://127.0.0.1:9/mcp")!) == "Bearer synthetic-access-new")
        #expect(await transport.requests.count == 2)
        for name in ["mcp-accounts.json", "mcp-servers.json"] {
            let text = String(decoding: try Data(contentsOf: root.appending(path: name)), as: UTF8.self)
            #expect(!text.contains("synthetic-access")); #expect(!text.contains("synthetic-refresh"))
        }
        await model.logoutMCPAccount(serverID: "mail", accountKey: "default")
        #expect(!(await credentials.contains(credential)))
    }
    @Test(.timeLimit(.minutes(1))) @MainActor func logoutDuringTokenExchangeCannotCommitLateCredential() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-late-token-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = OAuthAppPausedTransport()
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.mcp.\(UUID().uuidString)")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpOAuthTransport: transport, mcpOAuthBrowserOpener: { url in
            guard let callback = Self.oauthCallback(from: url) else { return false }
            Task { _ = try? await URLSession.shared.data(from: callback) }
            return true
        }, credentialStoreOverride: credentials)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://127.0.0.1:9/mcp")
        let original = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        let authentication = Task { @MainActor in
            await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
                authorizationEndpoint: "https://auth.example.test/authorize",
                tokenEndpoint: "https://auth.example.test/token", clientID: "public-client", scopes: "", audience: "")
        }
        defer { authentication.cancel(); Task { await transport.release() } }
        for _ in 0..<500 where !(await transport.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.entered)
        let attempt = try #require(model.mcpOAuthAttemptIDs[original.id])
        let reference = "keychain:account.\(original.id.uuidString.lowercased()).authorization.\(attempt.uuidString.lowercased())"
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        await model.logoutMCPAccount(serverID: "mail", accountKey: "default")
        await transport.release()
        await authentication.value
        let current = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        #expect(current.id == original.id)
        #expect(current.authStatus == .signedOut)
        #expect(current.tokenReference == nil)
        #expect(!(await credentials.contains(credential)))
    }

    @Test @MainActor func failedManualReauthenticationPreservesPreviousCredential() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-reauth-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.mcp.\(UUID().uuidString)")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://127.0.0.1:9/mcp")
        await model.authenticateMCPAccount(serverID: "mail", accountKey: "default", bearerToken: "synthetic-old-token")
        let previous = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        let reference = try #require(previous.tokenReference)
        let credential = CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))
        defer { Task { try? await credentials.remove(credential) } }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        await model.authenticateMCPAccount(serverID: "mail", accountKey: "default", bearerToken: "synthetic-new-token")
        #expect(model.errorMessage != nil)
        #expect(model.mcpAccountDefinitions.first?.accounts.first == previous)
        #expect(try await model.mcpCredentialStore.authorization(reference: reference, resourceEndpoint: URL(string: "https://127.0.0.1:9/mcp")!) == "Bearer synthetic-old-token")
    }

    @Test @MainActor func oauthRejectsInjectedStateBeforeOpeningBrowserOrChangingAccount() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-parameters-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = OAuthAppSafetyProbe(), browser = OAuthAppBrowserProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpOAuthTransport: probe, mcpOAuthBrowserOpener: { _ in browser.opened = true; return true })
        await model.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://127.0.0.1:9/mcp")
        let previous = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        await model.authenticateMCPAccountOAuth(serverID: "mail", accountKey: "default",
            authorizationEndpoint: "https://auth.example.test/authorize?%73tate=attacker",
            tokenEndpoint: "https://auth.example.test/token", clientID: "public-client", scopes: "", audience: "")
        let current = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        #expect(current == previous)
        #expect(model.mcpOAuthInProgressSlotIDs.isEmpty)
        #expect(model.errorMessage != nil)
        #expect(!browser.opened)
        #expect(await probe.calls == 0)
    }

    @Test @MainActor func oauthAuthenticatesOnlyTheExactSlotAndDoesNotPersistTokenBytes() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let accessToken = "oauth-access-secret-\(UUID().uuidString)"
        let refreshToken = "oauth-refresh-secret-\(UUID().uuidString)"
        let response = try JSONSerialization.data(withJSONObject: [
            "access_token": accessToken,
            "refresh_token": refreshToken,
            "token_type": "Bearer",
        ])
        let model = AppModel(
            applicationSupportRoot: root,
            bootstrapImmediately: false,
            mcpOAuthTransport: FixedMCPOAuthTransport(body: response),
            mcpOAuthBrowserOpener: { authorizationURL in
                guard let callback = Self.oauthCallback(from: authorizationURL) else { return false }
                Task { _ = try? await URLSession.shared.data(from: callback) }
                return true
            }
        )
        await model.addMCPHTTPServer(identifier: "calendar", displayName: "Calendar", endpoint: "https://example.test/mcp")
        let original = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        await model.addMCPAccount(
            serverID: "calendar", sourceServerIdentifier: original.serverIdentifier,
            accountKey: "work", displayName: "Work"
        )

        await model.authenticateMCPAccountOAuth(
            serverID: "calendar", accountKey: "work",
            authorizationEndpoint: "https://auth.example.test/authorize",
            tokenEndpoint: "https://auth.example.test/token",
            clientID: "public-desktop-client", scopes: "mcp.read mcp.write", audience: "https://example.test"
        )

        let definition = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" }))
        let work = try #require(definition.accounts.first(where: { $0.accountKey == "work" }))
        let unchanged = try #require(definition.accounts.first(where: { $0.id == original.id }))
        let reference = try #require(work.tokenReference)
        #expect(work.authStatus == .authenticated)
        #expect(unchanged.authStatus == .signedOut)
        #expect(unchanged.tokenReference == nil)
        #expect(try await model.mcpCredentialStore.authorization(reference: reference, resourceEndpoint: URL(string: "https://example.test/mcp")!) == "Bearer \(accessToken)")

        for name in ["mcp-accounts.json", "mcp-servers.json"] {
            let bytes = try Data(contentsOf: root.appending(path: name))
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains(accessToken))
            #expect(!text.contains(refreshToken))
        }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func oauthStateMismatchFailsAndLateCallbackAfterLogoutCannotCommit() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-fence-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let response = try JSONSerialization.data(withJSONObject: [
            "access_token": "must-not-commit", "token_type": "Bearer",
        ])
        let mismatchModel = AppModel(
            applicationSupportRoot: root.appending(path: "mismatch"),
            bootstrapImmediately: false,
            mcpOAuthTransport: FixedMCPOAuthTransport(body: response),
            mcpOAuthBrowserOpener: { authorizationURL in
                guard let callback = Self.oauthCallback(from: authorizationURL, state: "wrong-state") else { return false }
                Task { _ = try? await URLSession.shared.data(from: callback) }
                return true
            }
        )
        await mismatchModel.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://example.test/mcp")
        await mismatchModel.authenticateMCPAccountOAuth(
            serverID: "mail", accountKey: "default",
            authorizationEndpoint: "https://auth.example.test/authorize",
            tokenEndpoint: "https://auth.example.test/token",
            clientID: "public-client", scopes: "", audience: ""
        )
        #expect(mismatchModel.mcpAccountDefinitions.first?.accounts.first?.authStatus == .failed)
        #expect(mismatchModel.mcpAccountDefinitions.first?.accounts.first?.tokenReference == nil)

        // Wait for the actual opener event, not a two-second scheduling window.
        // Buffering also covers an opener that fires before the iterator starts.
        let capture = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingOldest(1))
        defer { capture.continuation.finish() }
        let lateModel = AppModel(
            applicationSupportRoot: root.appending(path: "late"),
            bootstrapImmediately: false,
            mcpOAuthTransport: FixedMCPOAuthTransport(body: response),
            mcpOAuthBrowserOpener: { url in capture.continuation.yield(url); return true }
        )
        await lateModel.addMCPHTTPServer(identifier: "mail", displayName: "Mail", endpoint: "https://example.test/mcp")
        let authentication = Task { @MainActor in
            await lateModel.authenticateMCPAccountOAuth(
                serverID: "mail", accountKey: "default",
                authorizationEndpoint: "https://auth.example.test/authorize",
                tokenEndpoint: "https://auth.example.test/token",
                clientID: "public-client", scopes: "", audience: ""
            )
        }
        defer { authentication.cancel() }
        var urls = capture.stream.makeAsyncIterator()
        let authorizationURL = try #require(await urls.next())
        await lateModel.logoutMCPAccount(serverID: "mail", accountKey: "default")
        if let callback = Self.oauthCallback(from: authorizationURL) {
            _ = try? await URLSession.shared.data(from: callback)
        }
        await authentication.value
        let lateSlot = try #require(lateModel.mcpAccountDefinitions.first?.accounts.first)
        #expect(lateSlot.authStatus == .signedOut)
        #expect(lateSlot.tokenReference == nil)
    }

    @Test @MainActor func oauthRejectsInsecureOrInvalidInputWithoutEnteringPendingState() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-oauth-invalid-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let response = try JSONSerialization.data(withJSONObject: ["access_token": "unused", "token_type": "Bearer"])
        let model = AppModel(
            applicationSupportRoot: root, bootstrapImmediately: false,
            mcpOAuthTransport: FixedMCPOAuthTransport(body: response),
            mcpOAuthBrowserOpener: { _ in false }
        )
        await model.addMCPHTTPServer(identifier: "docs", displayName: "Docs", endpoint: "https://example.test/mcp")
        await model.authenticateMCPAccountOAuth(
            serverID: "docs", accountKey: "default",
            authorizationEndpoint: "http://auth.example.test/authorize",
            tokenEndpoint: "not a URL", clientID: "", scopes: "bad scope", audience: ""
        )
        let slot = try #require(model.mcpAccountDefinitions.first?.accounts.first)
        #expect(slot.authStatus == .signedOut)
        #expect(slot.tokenReference == nil)
        #expect(model.mcpOAuthInProgressSlotIDs.isEmpty)
    }

    @Test @MainActor func appMethodsKeepAccountsRuntimesPreferencesAndTokensIsolated() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-account-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)

        await model.addMCPHTTPServer(
            identifier: "calendar", displayName: "Calendar",
            endpoint: "https://127.0.0.1:9/mcp"
        )
        #expect(model.errorMessage == nil)
        let definition = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" }))
        let defaultSlot = try #require(definition.accounts.first)

        await model.addMCPAccount(
            serverID: definition.id, sourceServerIdentifier: defaultSlot.serverIdentifier,
            accountKey: "personal", displayName: "Personal Calendar"
        )
        #expect(model.mcpConfigs.count == 2)
        #expect(Set(model.mcpConfigs.map(\.identifier)).count == 2)
        var personal = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" })?.accounts.first(where: { $0.accountKey == "personal" }))

        await model.authenticateMCPAccount(
            serverID: "calendar", accountKey: "personal", bearerToken: "real-manual-token"
        )
        personal = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" })?.accounts.first(where: { $0.accountKey == "personal" }))
        let reference = try #require(personal.tokenReference)
        #expect(personal.authStatus == .authenticated)
        #expect(await model.credentials.contains(CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)"))))
        #expect(try await model.mcpCredentialStore.authorization(reference: reference, resourceEndpoint: URL(string: "https://127.0.0.1:9/mcp")!) == "Bearer real-manual-token")

        await model.saveMCPAccountPreferences(
            serverID: "calendar", accountKey: "personal",
            disabledTools: ["delete"], customInstructions: "Use personal data only."
        )
        let personalConfig = try #require(model.mcpConfigs.first(where: { $0.identifier == personal.serverIdentifier }))
        let defaultConfig = try #require(model.mcpConfigs.first(where: { $0.identifier == defaultSlot.serverIdentifier }))
        #expect(personalConfig.disabledTools == ["delete"])
        #expect(personalConfig.customInstructions == "Use personal data only.")
        #expect(defaultConfig.disabledTools.isEmpty)

        await model.renameMCPAccount(
            serverID: "calendar", accountKey: "personal",
            newAccountKey: "home", displayName: "Home Calendar"
        )
        let renamed = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" })?.accounts.first(where: { $0.accountKey == "home" }))
        #expect(renamed.serverIdentifier == personal.serverIdentifier)

        await model.logoutMCPAccount(serverID: "calendar", accountKey: "home")
        let loggedOut = try #require(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" })?.accounts.first(where: { $0.accountKey == "home" }))
        #expect(loggedOut.authStatus == .signedOut)
        #expect(loggedOut.tokenReference == nil)
        #expect(!(await model.credentials.contains(CredentialRef(providerID: ProviderID(rawValue: "mcp.\(reference)")))))

        await model.removeMCPAccount(serverID: "calendar", accountKey: "home")
        #expect(model.mcpAccountDefinitions.first(where: { $0.id == "calendar" })?.accounts.map(\.accountKey) == ["default"])
        #expect(model.mcpConfigs.map(\.identifier) == [defaultSlot.serverIdentifier])
    }

    @Test @MainActor func bootstrapReconcilesLegacyConfigWithoutDroppingIt() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-mcp-migration-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try MCPServerConfig(
            identifier: "legacy", displayName: "Legacy",
            transport: .streamableHTTP(url: URL(string: "https://127.0.0.1:9/mcp")!, headerReferences: [:]),
            enabled: false
        )
        try await MCPConfigurationStore(url: root.appending(path: "mcp-servers.json")).save([config])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        #expect(model.mcpConfigs.map(\.identifier) == ["legacy"])
        #expect(model.mcpAccountDefinitions.first(where: { $0.id == "legacy" })?.accounts.first?.serverIdentifier == "legacy")
    }

    private static func oauthCallback(from authorizationURL: URL, state override: String? = nil) -> URL? {
        guard let items = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false)?.queryItems,
              let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
              let state = override ?? items.first(where: { $0.name == "state" })?.value,
              var components = URLComponents(string: redirect) else { return nil }
        components.queryItems = [URLQueryItem(name: "code", value: "integration-code"), URLQueryItem(name: "state", value: state)]
        return components.url
    }
}

@MainActor
private final class OAuthAppBrowserProbe { var opened = false }

private actor OAuthAppSafetyProbe: MCPOAuthTokenTransport {
    private(set) var calls = 0
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        calls += 1
        throw MCPOAuthFlowError.transport
    }
}

private actor OAuthAppPausedTransport: MCPOAuthTokenTransport {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        return .init(statusCode: 200, finalURL: expectedEndpoint, body: Data(#"{"access_token":"fixture-only"}"#.utf8))
    }
    func release() { continuation?.resume(); continuation = nil }
}
