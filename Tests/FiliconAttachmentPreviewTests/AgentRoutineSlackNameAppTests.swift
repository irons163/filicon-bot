import AppKit
import SwiftUI
import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconAutomations
import FiliconChannels
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor RoutineNameAppProbe {
    private(set) var reads = 0
    private(set) var outcomes: [Bool] = []
    func directory() -> [ChannelConversationInfo] { reads += 1; return [.init(id: "C123", name: "design")] }
    func record(_ failed: Bool) { outcomes.append(failed) }
}
private struct RoutineNameAppConnector: ChannelConnector {
    let probe: RoutineNameAppProbe
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Named channel fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { AsyncThrowingStream { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Routine name proposal sent a channel message")
    }
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo] { await probe.directory() }
}
private struct RoutineNameAppProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "routine-name-fixture", displayName: "Routine name fixture", requiresAPIKey: false)
    let body: @Sendable (InferenceRequest, @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async throws -> Void
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> { AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) } }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await body(request, executeTool)
                    continuation.yield(.textDelta("PASS")); continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Slack routine name review in the app", .serialized, .timeLimit(.minutes(1)))
struct AgentRoutineSlackNameAppTests {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(predicate())
    }

    @Test(arguments: ["approve", "deny", "configuration-aba", "credential", "stop", "account"], ["create", "update"])
    func modelNameProposalShowsSourceAndCanonicalIDBeforeAnExplicitDecision(mode: String, action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "routine-name-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json")), probe = RoutineNameAppProbe()
        let connector = RoutineNameAppConnector(probe: probe); await channels.register(connector)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, channelService: channels, channelConnectors: [connector])
        let owner = try #require(await model.createAgent(name: "Planner", summary: "", instructions: "",
            providerID: "routine-name-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Routine review", summary: "", memberIDs: [owner.id]))
        let group = try #require(model.groups.first)
        let connection = try await channels.saveConnection(.init(connectorID: "slack", displayName: "Design workspace",
            accountLabel: "C123", secretReference: "keychain://channels/fixture", agentID: owner.id, ownerAccountID: "local"))
        await model.createAutomation(agentID: owner.id, name: "Existing", prompt: "Existing task", schedule: "@daily")
        let existing = try #require(model.automations.first), before = model.automations
        var fields: [String: Any] = ["target": "routine", "action": action, "name": "Named review", "prompt": "Review future designs",
            "trigger": ["type": "slack", "channel": "#design", "match": ["kind": "keyword", "keyword": "review"]]]
        if action == "update" { fields["id"] = existing.id.uuidString }
        let payload = try JSONSerialization.data(withJSONObject: fields)
        await model.registry.register(RoutineNameAppProvider { request, execute in
            #expect(request.tools.first { $0.name == "update_state" }?.description?.contains("#channel-name") == true)
            do {
                let result = try await execute(.init(id: "named-routine", name: "update_state", argumentsJSON: payload))
                await probe.record(result.isError)
            } catch { await probe.record(true) }
        })
        let task = Task { await model.sendGroupMessage(groupID: group.id, text: "@Planner propose a Slack routine") }
        try await waitUntil { !model.pendingAutoReviewApprovals.isEmpty }
        let approval = try #require(model.pendingAutoReviewApprovals.first)
        let metadata = approval.action.context.metadata
        expectNoDifference(metadata["agentRoutineSlackTrigger"], "true")
        let raw = try #require(metadata["agentRoutineSlackNameResolutions"])
        let notes = try JSONDecoder().decode([AutomationSlackNameResolution].self, from: Data(raw.utf8))
        expectNoDifference(notes, [.init(name: "#design", channelID: "C123", connectionID: connection.id, connectionName: connection.displayName)])
        #expect(metadata["agentRoutineTrigger"]?.contains("C123") == true)
        #expect(metadata["agentRoutineTrigger"]?.contains("#design") == false)
        expectNoDifference(model.automations, before)
        if mode == "configuration-aba" {
            var changed = connection; changed.accountLabel = "COTHER"
            _ = try await channels.saveConnection(changed); _ = try await channels.saveConnection(connection)
        }
        if mode == "credential" { try await channels.commitCredential(connectionID: connection.id) { _ in (result: (), changed: false) } }
        if mode == "stop" { await model.stopGroup(id: group.id) }
        else if mode == "account" {
            await model.cancelAutoReviewApprovals(nextAccountID: "other"); model.settings.accountScope = "other"
        } else { await model.resolveGroupApproval(approval, groupID: group.id, approve: mode != "deny") }
        await task.value
        #expect(model.runningGroups.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        let stored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let definitions = await stored.list(), named = definitions.filter { $0.name == "Named review" }
        expectNoDifference(named.count, mode == "approve" ? 1 : 0)
        if mode == "approve" {
            let saved = try #require(named.first)
            expectNoDifference(saved.trigger, .platform(.slack(try .init(channel: "C123", match: .keyword("review")))))
            expectNoDifference(saved.agentID, owner.id)
            #expect(saved.lastRunAt == nil)
            let history = await stored.history(automationID: saved.id)
            expectNoDifference(history, [])
        } else {
            expectNoDifference(definitions.map(\.trigger), before.map(\.trigger))
            expectNoDifference(definitions.map(\.name), before.map(\.name))
        }
        let deliveries = await channels.deliveries(), reads = await probe.reads
        expectNoDifference(deliveries, []); expectNoDifference(reads, 1)
        let ledger = try StorageQuotaLedger.live(dataRoot: root), usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func nativeApprovalDisplaysTheResolvedNameAndIDInSevenLanguages(language: String) async throws {
        let notes = [AutomationSlackNameResolution(name: "#design", channelID: "C123", connectionID: UUID(), connectionName: "Design workspace")]
        let metadata = ["agentRoutineAction": "create", "agentName": "Planner", "agentRoutineName": "Design review",
            "agentRoutinePrompt": "Review future designs", "agentRoutineEnabled": "true", "agentRoutineSlackTrigger": "true",
            "agentRoutineTrigger": #"{"type":"slack","channel":"C123"}"#,
            "agentRoutineSlackNameResolutions": String(decoding: try JSONEncoder().encode(notes), as: UTF8.self)]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: AgentRoutineApprovalDetails(metadata: metadata).padding(20)
                    .frame(width: 520).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 520, height: 1200); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 1200)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appending(path: "slack-routine-name-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
