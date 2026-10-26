import AppKit
import SwiftUI
import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconChannels
import FiliconAutomations
@testable import Filicon

private actor SlackNameGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
private struct SlackNameFixtureConnector: ChannelConnector {
    let gate: SlackNameGate?
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Slack fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Name lookup sent a message")
    }
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo] {
        if let gate { await gate.wait() }
        return [.init(id: "C123", name: "design"), .init(id: "C456", name: "design-review")]
    }
}

@MainActor @Suite("Slack conversation names in routine editors", .serialized, .timeLimit(.minutes(1)))
struct SlackConversationNamePickerTests {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(predicate())
    }
    private struct Fixture {
        let root: URL
        let model: AppModel
        let service: ChannelService
        let connection: ChannelConnection
    }
    private func fixture(gate: SlackNameGate? = nil) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-name-app-\(UUID())")
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = try await service.saveConnection(.init(connectorID: "slack", displayName: "Review workspace",
            accountLabel: "C123,C456", secretReference: "keychain://channels/fixture", ownerAccountID: "local"))
        await service.register(SlackNameFixtureConnector(gate: gate))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            channelService: service, channelConnectors: [SlackNameFixtureConnector(gate: gate)])
        await model.reloadWorkspaceData()
        return .init(root: root, model: model, service: service, connection: connection)
    }

    @Test func lookupSelectionCreatesEditsAndReopensAnExactIDRoutineWithoutRunningIt() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let access = f.model.slackDirectoryAccess, lookup = SlackConversationLookup()
        let channelBytes = try Data(contentsOf: f.root.appending(path: "channels.json"))
        lookup.load(access: access, connectionID: f.connection.id)
        try await waitUntil { !lookup.loading }
        #expect(lookup.failure == nil && lookup.hasLoaded)
        expectNoDifference(lookup.matches("#design").map(\.id), ["C123", "C456"])
        #expect(lookup.matches("missing").isEmpty)
        let chosen = try #require(lookup.values.first { $0.id == "C123" })
        let id = try #require(lookup.selectedID(chosen, access: access))
        var listener = AutomationListenerDraft.defaults(for: .slack, id: UUID())
        listener.primary = id; listener.secondary = "keyword"; listener.tertiary = "Review"
        let trigger = try listener.trigger
        let owner = try #require(await f.model.createAgent(name: "Routine owner", summary: "", instructions: "",
            providerID: "fake", modelID: "fake-stream"))
        await f.model.createAutomation(agentID: owner.id, name: "Design review", prompt: "Review matched text", trigger: trigger)
        let saved = try #require(f.model.automations.first)
        expectNoDifference(saved.trigger, .platform(.slack(try .init(channel: "C123", match: .keyword("Review")))))
        let session = try #require(f.model.beginAutomationEdit(saved))
        var edit = RoutineEditDraft(saved)
        edit.listeners[0].primary = try #require(lookup.selectedID(lookup.values[1], access: access))
        try await f.model.saveAutomationEdit(session, draft: edit)
        let reopened = try AutomationService(storeURL: f.root.appending(path: "automations.json"))
        let durable = try #require(await reopened.list().first)
        expectNoDifference(durable.trigger, .platform(.slack(try .init(channel: "C456", match: .keyword("Review")))))
        let history = await reopened.history(automationID: saved.id)
        #expect(history.isEmpty)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "channels.json")), channelBytes)
        #expect(f.model.channelDeliveries.isEmpty)
    }

    @Test(arguments: ["account", "configuration-aba", "dismiss"])
    func cancelledOrReplacedLookupCannotSupplyLateNames(mode: String) async throws {
        let gate = SlackNameGate(), f = try await fixture(gate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lookup = SlackConversationLookup()
        lookup.load(access: f.model.slackDirectoryAccess, connectionID: f.connection.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        if mode == "account" {
            await f.model.cancelAutoReviewApprovals(nextAccountID: "other")
            f.model.settings.accountScope = "other"
            #expect(f.model.slackDirectoryAccess.connections.isEmpty)
        }
        if mode == "configuration-aba" {
            var changed = f.connection; changed.accountLabel = "COTHER"
            _ = try await f.service.saveConnection(changed); _ = try await f.service.saveConnection(f.connection)
        }
        if mode == "dismiss" { lookup.clear() }
        await gate.release()
        try await waitUntil { !lookup.loading }
        #expect(lookup.values.isEmpty && lookup.failure == nil)
        #expect(lookup.selectedID(.init(id: "C123", name: "design"), access: f.model.slackDirectoryAccess) == nil)
    }

    @Test func selectionRequiresTheCurrentAccountGenerationAndConnectionSnapshot() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let access = f.model.slackDirectoryAccess, lookup = SlackConversationLookup()
        lookup.load(access: access, connectionID: f.connection.id)
        try await waitUntil { !lookup.loading }
        let value = try #require(lookup.values.first)
        let newer = SlackDirectoryAccess(accountID: access.accountID, generation: access.generation + 1,
            connections: access.connections, lookup: access.lookup)
        #expect(lookup.selectedID(value, access: newer) == nil)
        var changed = f.connection; changed.secretReference = "keychain://channels/replacement"
        let replaced = SlackDirectoryAccess(accountID: access.accountID, generation: access.generation,
            connections: [changed], lookup: access.lookup)
        #expect(lookup.selectedID(value, access: replaced) == nil)
        #expect(lookup.selectedID(.init(id: "CUNKNOWN", name: value.name), access: access) == nil)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func lookupControlsRenderInTheActualRoutineEditor(language: String) async throws {
        let connection = ChannelConnection(connectorID: "slack", displayName: "Review workspace",
            accountLabel: "C123", secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        let access = SlackDirectoryAccess(accountID: "local", generation: 1, connections: [connection]) { _ in [] }
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        var listener = AutomationListenerDraft.defaults(for: .slack, id: UUID()); listener.primary = "C123"
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: AutomationListenerEditor(listener: .constant(listener), canRemove: false, remove: {})
                    .padding(20).frame(width: 520).background(FiliconTheme.canvas)
                    .environment(\.slackDirectoryAccess, access)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 520, height: 800); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 800)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appending(path: "slack-names-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
