import Foundation
import Testing
import FiliconDomain
import FiliconSettings
@testable import Filicon

@Suite("Workspace navigation app bridge")
struct WorkspaceNavigationBridgeTests {
    @Test func everyRouteRoundTripsWithoutChangingConversationIdentity() {
        let id = UUID()
        let routes: [WorkspaceRoute] = [
            .conversation(id), .search, .agents, .groups, .automations,
            .channels, .mcp, .computer, .plugins, .hiddenChats,
            .sharedRooms, .account,
        ]
        for route in routes {
            #expect(WorkspaceRoute(route.navigationDestination) == route)
        }
        #expect(WorkspaceRoute(.conversation(id)) == .conversation(id))
    }

    @Test @MainActor func appNavigationRecordsBranchesAndRestoresRoutesWithoutDuplicatingHistory() {
        let root = TestScratch.directory
            .appending(path: "filicon-navigation-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)

        model.selectRoute(.agents)
        model.selectRoute(.plugins)
        #expect(model.canGoBack)
        model.goBack()
        #expect(model.route == .agents)
        #expect(model.canGoForward)

        model.selectRoute(.computer)
        #expect(model.route == .computer)
        #expect(!model.canGoForward)
        model.goBack()
        #expect(model.route == .agents)
        model.goForward()
        #expect(model.route == .computer)
    }

    @Test @MainActor func deletingConversationRemovesItsHistoricalDestination() {
        let root = TestScratch.directory
            .appending(path: "filicon-navigation-delete-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let conversation = Conversation(title: "Temporary")
        model.conversations = [conversation]
        model.selectRoute(.conversation(conversation.id))

        model.deleteConversation(id: conversation.id)

        #expect(!model.navigationHistory.entries.contains(.conversation(conversation.id)))
        #expect(model.route != .conversation(conversation.id))
    }

    @Test @MainActor func bootstrapDefersNavigationWritesUntilSavedHistoryBecomesReadable() async throws {
        let root = TestScratch.directory
            .appending(path: "filicon-navigation-unavailable-\(UUID().uuidString)", directoryHint: .isDirectory)
        let url = root.appending(path: "workspace-navigation.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = WorkspaceNavigationHistory(entries: [.search, .agents], index: 1)
        let bytes = try JSONEncoder().encode(original)
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        model.selectRoute(.plugins)
        #expect(!FileManager.default.isReadableFile(atPath: url.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == bytes)

        await model.retryWorkspaceNavigationIfNeeded()
        #expect(model.navigationHistory.entries == [.search, .agents, .plugins])
        #expect(model.route == .plugins)
    }
}
