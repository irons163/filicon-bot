#if FILICON_LIMITED_BETA
import Foundation
import Testing
@testable import Filicon
import FiliconChannels
import FiliconMCP
import FiliconPlugins
import FiliconDomain
import FiliconProviderKit

private actor LimitedBetaMCPProbe: MCPConnectionFactory {
    private(set) var attempts = 0
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        attempts += 1
        throw MCPError.unavailable("Unexpected connection")
    }
}

private actor LimitedBetaChatProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct LimitedBetaChatProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "limited-beta-chat-test", displayName: "Beta test", requiresAPIKey: false, supportsToolCalling: true)
    let probe: LimitedBetaChatProbe
    func models() async throws -> [AIModel] { [.init(id: "limited-beta-chat-model")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await probe.record(request)
                continuation.yield(.responseStarted(id: "beta-test"))
                continuation.yield(.textDelta("beta answer"))
                continuation.yield(.completed(.stop))
                continuation.finish()
            }
        }
    }
}

@Suite("Limited beta release")
@MainActor
struct LimitedBetaReleaseTests {
    @Test func toolCapableProviderStreamsAVisibleAnswerWithoutTools() async throws {
        let root = TestScratch.directory.appending(path: "filicon-beta-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let probe = LimitedBetaChatProbe()
        await model.registry.register(LimitedBetaChatProvider(probe: probe))
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[index].providerID = "limited-beta-chat-test"
        model.conversations[index].modelID = "limited-beta-chat-model"
        await model.refreshModels()
        model.draft = "beta question"
        model.send()
        for _ in 0..<400 {
            if !(await probe.requests).isEmpty && !model.running.contains(id) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try #require(await probe.requests.first)
        #expect(request.tools.isEmpty)
        #expect(model.conversations[index].messages.contains { $0.role == .assistant && $0.text == "beta answer" && $0.deliveryStatus == .succeeded })
    }

    @Test func separateDataRootIgnoresProductionOverride() throws {
        let home = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-startup-tests/filicon-beta-home-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let other = home.appending(path: "production")
        let context = try AppStartupContext.production(environment: ["FILICON_DATA_ROOT": other.path], homeDirectory: home)
        #expect(context.root.path == home.appending(path: "Library/Application Support/Filicon Limited Beta").path)
        #expect(!FileManager.default.fileExists(atPath: other.path))
    }

    @Test func persistedMCPConfigurationCannotStartOnBootOrReload() async throws {
        let root = TestScratch.directory.appending(path: "filicon-beta-persisted-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: .stdio(executable: "/bin/echo", arguments: [], environmentReferences: [:], workingDirectory: nil))
        try await MCPConfigurationStore(url: root.appending(path: "mcp-servers.json")).save([config])
        let factory = LimitedBetaMCPProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, mcpConnectionFactoryOverride: factory)
        await model.bootstrap()
        await model.reloadWorkspaceData()
        await model.refreshMCP()
        #expect(await factory.attempts == 0)
        #expect(model.mcpConfigs.isEmpty)
        #expect(model.mcpCatalog.tools.isEmpty)
    }

    @Test func blockedRoutesAndIntegrationEntryPointsStayUnavailable() async throws {
        let root = TestScratch.directory.appending(path: "filicon-beta-model-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.isBootstrapped)
        let original = model.route
        for route in [WorkspaceRoute.channels, .mcp, .plugins, .agents, .automations, .sharedRooms, .account, .computer] {
            model.selectRoute(route)
            #expect(model.route == original)
        }
        await model.addMCPHTTPServer(identifier: "test", displayName: "Test", endpoint: "https://example.invalid/mcp")
        await model.connectGmailMCP(clientID: "fixture", allowDrafts: false)
        await model.configurePluginCatalog("https://example.invalid/catalog")
        #expect(model.mcpConfigs.isEmpty)
        #expect(model.channelDescriptors.isEmpty)
        #expect(model.pluginCatalogEntries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "mcp-servers.json").path))
    }

    @Test func servicesRejectMCPPluginsAndChannelsEvenWithoutUI() async throws {
        let root = TestScratch.directory.appending(path: "filicon-beta-services-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "" }))
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: .stdio(executable: "/bin/echo", arguments: [], environmentReferences: [:], workingDirectory: nil))
        do { try await service.replaceConfigs([config]); Issue.record("MCP configuration was accepted") }
        catch { #expect(error is MCPError) }
        #expect(await service.configsSnapshot().isEmpty)
        #expect(await service.catalog().tools.isEmpty)

        let store = PluginStore(fileURL: root.appending(path: "plugins.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore())
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        let source = PluginInstallSource.directory(root.appending(path: "fixture"))
        do { _ = try await installer.importUserPlugin(from: source); Issue.record("Plugin import was accepted") }
        catch { #expect((error as? PluginError) == .installDenied) }
        let entry = PluginCatalogEntry(manifest: .init(id: "fixture", name: "Fixture", version: "1.0.0"))
        do { _ = try await installer.install(entry: entry, from: source); Issue.record("Plugin installation was accepted") }
        catch { #expect((error as? PluginError) == .installDenied) }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "plugins").path))

        let channels = try ChannelService(storeURL: root.appending(path: "channels.json"))
        await channels.register(SlackChannelConnector(resolveSecret: { _ in "" }))
        #expect(await channels.connectorDescriptors().isEmpty)
        do { try await channels.start(connectionID: UUID(), onInbound: { _ in }); Issue.record("Channel start was accepted") }
        catch { #expect(error is ChannelServiceError) }
    }
}
#endif
