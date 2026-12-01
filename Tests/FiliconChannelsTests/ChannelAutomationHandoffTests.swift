import Foundation
import Testing
@testable import FiliconChannels

private struct HandoffConnector: ChannelConnector {
    let envelope: ChannelEnvelope
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Isolated fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        .init { stream in stream.yield(envelope); stream.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Unexpected send")
    }
}
private struct BatchHandoffConnector: ChannelConnector {
    let envelopes: [ChannelEnvelope]
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Isolated fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        .init { stream in for envelope in envelopes { stream.yield(envelope) }; stream.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Unexpected send")
    }
}
private struct RetryingHandoffConnector: ChannelBackpressuredConnector {
    let envelope: ChannelEnvelope
    var attempts: HandoffListenerProbe? = nil
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Isolated fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { .init { $0.finish() } }
    func consumeInbound(connection: ChannelConnection, receive: @escaping @Sendable (ChannelEnvelope) async throws -> Void) async throws {
        await attempts?.accepted()
        try await receive(envelope)
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Unexpected send")
    }
}

private actor HandoffListenerProbe {
    private(set) var count = 0
    func accepted() { count += 1 }
}

private actor HandoffRetryGate {
    private(set) var waiting = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { waiting = true; await withCheckedContinuation { continuation = $0 } }
    func open() { continuation?.resume(); continuation = nil }
}

private final class HandoffWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func afterWrite() throws {
        let fail = lock.withLock { let value = armed; armed = false; return value }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class HandoffCommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var entered = false
    var isWaiting: Bool { lock.withLock { entered } }
    func wait() throws {
        lock.withLock { entered = true }
        guard release.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
    }
    func open() { release.signal() }
}

@Suite("Durable channel automation handoff")
struct ChannelAutomationHandoffTests {
    @Test(.timeLimit(.minutes(1))) func blockedCredentialSnapshotsDoNotStarveSwiftTasks() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-snapshot-executors-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let services = try (0..<12).map { try ChannelService(storeURL: root.appending(path: "\($0).json")) }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let snapshots = services.map { service in
            Task.detached {
                try await service.withCredentialSnapshot { _ in
                    entered.signal()
                    guard release.wait(timeout: .now() + 20) == .success else { throw CancellationError() }
                }
            }
        }
        defer { for _ in snapshots { release.signal() }; for snapshot in snapshots { snapshot.cancel() } }
        for _ in snapshots {
            let reached = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: entered.wait(timeout: .now() + 15) == .success)
                }
            }
            try #require(reached)
        }
        let witness = Task.detached { 42 }
        #expect(await witness.value == 42)
        for _ in snapshots { release.signal() }
        for snapshot in snapshots { try await snapshot.value }
    }

    @Test func reviewedHandoffGroupRejectsChangesAndPreservesInbound() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-review-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "original-account")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "one",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture",
            text: "hello", cursor: "cursor-1")
        let probe = HandoffListenerProbe()
        await service.register(HandoffConnector(envelope: event))
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let reviewed = try #require(try await service.pendingAutomationHandoffGroups(accountID: "original-account").first)
        #expect(reviewed.count == 1 && reviewed.availability == .waiting)
        #expect(try await service.pendingAutomationHandoffGroups(accountID: "other").isEmpty)
        await #expect(throws: ChannelServiceError.concurrentUpdate) {
            try await service.discardAutomationHandoffGroup(reviewed, accountID: "other")
        }
        await #expect(throws: ChannelServiceError.concurrentUpdate) {
            try await service.discardAutomationHandoffGroup(reviewed, accountID: "original-account", commit: { _ in })
        }
        let handoff = try #require(try await service.pendingAutomationHandoffs(accountID: "original-account").first)
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: connection.id) { _ in (result: true, changed: true) }
        await #expect(throws: ChannelServiceError.concurrentUpdate) {
            try await service.discardAutomationHandoffGroup(reviewed, accountID: "original-account")
        }
        let changed = try #require(try await service.pendingAutomationHandoffGroups(accountID: "original-account").first)
        #expect(changed.count == 1 && changed.availability == .sourceChanged)
        try await service.discardAutomationHandoffGroup(changed, accountID: "original-account")
        let reopened = try ChannelService(storeURL: file)
        #expect(try await reopened.pendingAutomationHandoffGroups(accountID: "original-account").isEmpty)
        #expect(await reopened.inboundEvents().map(\.id) == [event.id])
        #expect(await reopened.connections().first?.cursor == "cursor-1")
        #expect(throws: CancellationError.self) { try handoff.commit {} }
    }

    @Test func reviewedHandoffGroupCannotDiscardAnEventAddedLater() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-growth-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let first = ChannelEnvelope(connectionID: connection.id, externalEventID: "one",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "one")
        let second = ChannelEnvelope(connectionID: connection.id, externalEventID: "two",
            address: first.address, senderID: "U1", senderDisplayName: "Fixture", text: "two")
        let probe = HandoffListenerProbe()
        await service.register(HandoffConnector(envelope: first))
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.count < 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let reviewed = try #require(try await service.pendingAutomationHandoffGroups(accountID: "local").first)
        await service.stop(connectionID: connection.id)
        await service.register(HandoffConnector(envelope: second))
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        while await probe.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.count == 2)
        await #expect(throws: ChannelServiceError.concurrentUpdate) {
            try await service.discardAutomationHandoffGroup(reviewed, accountID: "local")
        }
        let updated = try #require(try await service.pendingAutomationHandoffGroups(accountID: "local").first)
        #expect(updated.count == 2)
        try await service.discardAutomationHandoffGroup(updated, accountID: "local")
        #expect(await service.inboundEvents().count == 2)
    }

    @Test func discardWaitsForAnAlreadyAcceptedHandoffCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-discard-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "one",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "one")
        let received = HandoffListenerProbe()
        await service.register(HandoffConnector(envelope: event))
        try await service.start(connectionID: connection.id) { _ in await received.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await received.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let handoff = try #require(try await service.pendingAutomationHandoffs(accountID: "local").first)
        let other = try ChannelService(storeURL: file)
        let group = try #require(try await other.pendingAutomationHandoffGroups(accountID: "local").first)
        let gate = HandoffCommitGate(), finished = HandoffListenerProbe()
        let accepted = Task.detached { try handoff.commit { try gate.wait() } }
        defer { gate.open(); accepted.cancel() }
        while !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.isWaiting)
        let discard = Task { try await other.discardAutomationHandoffGroup(group, accountID: "local"); await finished.accepted() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await finished.count == 0)
        gate.open()
        try await accepted.value
        try await discard.value
        #expect(await finished.count == 1)
        #expect(throws: CancellationError.self) { try handoff.commit {} }
        #expect(await other.inboundEvents().count == 1)
    }

    @Test func authenticatedListenerPersistsHandoffBeforeCallingHost() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "original-account")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "delivery-1",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello")
        await service.register(HandoffConnector(envelope: event))
        let probe = HandoffListenerProbe()
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.count == 1)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let pending = try #require(object["pendingAutomationEvents"] as? [[String: Any]])
        #expect(pending.count == 1)
        #expect(pending.first?["envelopeID"] as? String == event.id)
        #expect(pending.first?["accountID"] as? String == "original-account")
        let reopened = try ChannelService(storeURL: file)
        #expect(try await reopened.pendingAutomationHandoffs(accountID: "other-account").isEmpty)
        let handoff = try #require(try await reopened.pendingAutomationHandoffs(accountID: "original-account").first)
        #expect(handoff.envelope.id == event.id && handoff.envelope.text == event.text)
        var committed = false
        try handoff.commit { committed = true }
        #expect(committed)
        try await reopened.acknowledgeAutomationHandoff(handoff)
        try await reopened.acknowledgeAutomationHandoff(handoff)
        let after = try ChannelService(storeURL: file)
        #expect(try await after.pendingAutomationHandoffs(accountID: "original-account").isEmpty)
    }

    @Test(arguments: ["save", "disable", "credential", "remove"])
    func editedConnectionCannotAuthorizeAnOldHandoff(mutation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "original-account")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "delivery-1",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello")
        await service.register(HandoffConnector(envelope: event))
        let probe = HandoffListenerProbe()
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let handoff = try #require(try await service.pendingAutomationHandoffs(accountID: "original-account").first)
        let other = try ChannelService(storeURL: file)
        switch mutation {
        case "save": try await other.saveConnection(connection)
        case "disable": try await other.setConnectionEnabled(id: connection.id, enabled: false)
        case "credential": _ = try await other.commitCredential(connectionID: connection.id) { _ in (result: true, changed: true) }
        default: _ = try await other.removeConnection(id: connection.id)
        }
        var invoked = false
        #expect(throws: CancellationError.self) { try handoff.commit { invoked = true } }
        #expect(!invoked)
        #expect(try await service.pendingAutomationHandoffs(accountID: "original-account").isEmpty)
    }

    @Test func committedListenerWriteWithReportedErrorSurvivesRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-write-fault-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), fault = HandoffWriteFault()
        let service = try ChannelService(storeURL: file, afterStoreWrite: { try fault.afterWrite() })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "delivery-1",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello", cursor: "1")
        await service.register(HandoffConnector(envelope: event))
        let probe = HandoffListenerProbe()
        fault.arm()
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while (try? await service.pendingAutomationHandoffs(accountID: "local").isEmpty) != false,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.count == 0)
        let reopened = try ChannelService(storeURL: file)
        let pending = try await reopened.pendingAutomationHandoffs(accountID: "local")
        #expect(pending.map(\.envelope.id) == [event.id])
        #expect(await reopened.connections().first?.cursor == "1")
    }

    @Test(arguments: ["stop", "replace"])
    func cancelledRetryCannotRestartAnOldListener(action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-retry-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), fault = HandoffWriteFault(), retry = HandoffRetryGate()
        let service = try ChannelService(storeURL: file, afterStoreWrite: { try fault.afterWrite() },
                                         inboundRetryDelay: { _ in await retry.wait() })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "delivery-1",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello")
        let attempts = HandoffListenerProbe(), received = HandoffListenerProbe()
        await service.register(RetryingHandoffConnector(envelope: event, attempts: attempts))
        fault.arm()
        try await service.start(connectionID: connection.id) { _ in await received.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await retry.waiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await retry.waiting)
        if action == "stop" { await service.stop(connectionID: connection.id) }
        else { try await service.saveConnection(connection) }
        await retry.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await attempts.count == 1)
        #expect(await received.count == 0)
    }

    @Test func connectionEditWaitsForDurableHandoffCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "delivery-1",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello")
        await service.register(HandoffConnector(envelope: event))
        let received = HandoffListenerProbe()
        try await service.start(connectionID: connection.id) { _ in await received.accepted() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await received.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let handoff = try #require(try await service.pendingAutomationHandoffs(accountID: "local").first)
        let other = try ChannelService(storeURL: file), gate = HandoffCommitGate()
        let commit = Task.detached { try handoff.commit { try gate.wait() } }
        defer { gate.open(); commit.cancel() }
        while !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.isWaiting)
        let started = HandoffListenerProbe(), finished = HandoffListenerProbe()
        let mutation = Task { await started.accepted(); try await other.saveConnection(connection); await finished.accepted() }
        while await started.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await finished.count == 0)
        gate.open()
        try await commit.value
        try await mutation.value
        #expect(await finished.count == 1)
        #expect(throws: CancellationError.self) { try handoff.commit {} }
    }

    @Test(arguments: [false, true])
    func pendingEventsAreNeverEvictedToAdvanceTheCursor(full: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-capacity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), seed = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await seed.saveConnection(connection)
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let revisions = try #require(document["publicationRevisions"] as? [String: String])
        let revision = try #require(revisions[connection.id.uuidString])
        let template = ChannelEnvelope(connectionID: connection.id, externalEventID: "template",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture", text: "hello")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let base = try #require(JSONSerialization.jsonObject(with: encoder.encode(template)) as? [String: Any])
        let pendingCount = ChannelService.maximumRetainedInboundEvents - (full ? 0 : 1)
        var envelopes: [[String: Any]] = [], pending: [[String: Any]] = []
        for index in 0..<ChannelService.maximumRetainedInboundEvents {
            let externalID = "old-\(index)"
            var envelope = base; envelope["externalEventID"] = externalID; envelopes.append(envelope)
            if index < pendingCount {
                pending.append(["envelopeID": "\(connection.id.uuidString):\(externalID)", "connectionID": connection.id.uuidString,
                    "accountID": "local", "configurationRevision": revision])
            }
        }
        document["inbound"] = envelopes; document["pendingAutomationEvents"] = pending
        try JSONSerialization.data(withJSONObject: document).write(to: file, options: .atomic)
        let retry = HandoffRetryGate()
        let service = try ChannelService(storeURL: file, inboundRetryDelay: { _ in await retry.wait() })
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "new-event", address: template.address,
            senderID: "U1", senderDisplayName: "Fixture", text: "hello", cursor: "new-cursor")
        await service.register(RetryingHandoffConnector(envelope: event))
        let probe = HandoffListenerProbe()
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if full ? !(await service.failureWakes().isEmpty) : await probe.count > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let handoffs = try await service.pendingAutomationHandoffs(accountID: "local")
        #expect(handoffs.count == ChannelService.maximumRetainedInboundEvents)
        let ids = Set(handoffs.map(\.envelope.id))
        #expect(ids.contains("\(connection.id.uuidString):old-0"))
        if full {
            #expect(await probe.count == 0)
            #expect(await service.connections().first?.cursor == nil)
            #expect(!ids.contains(event.id))
            while !(await retry.waiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await retry.waiting)
            let oldest = try #require(handoffs.first)
            try await service.acknowledgeAutomationHandoff(oldest)
            await retry.open()
            let retryDeadline = ContinuousClock.now + .seconds(10)
            while await probe.count == 0, ContinuousClock.now < retryDeadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(await probe.count == 1)
            #expect(await service.connections().first?.cursor == "new-cursor")
            #expect(try await service.pendingAutomationHandoffs(accountID: "local").contains { $0.envelope.id == event.id })
        } else {
            #expect(await probe.count == 1)
            #expect(await service.connections().first?.cursor == "new-cursor")
            #expect(ids.contains(event.id))
        }
        #expect(await service.inboundEvents().count == ChannelService.maximumRetainedInboundEvents)
        await service.stop(connectionID: connection.id)
        await retry.open()
    }

    @Test(arguments: ["identity", "timestamp", "payload"])
    func invalidEventStopsListenerWithoutAdvancingPastIt(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-handoff-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", ownerAccountID: "local")
        try await service.saveConnection(connection)
        let invalid = ChannelEnvelope(connectionID: connection.id,
            externalEventID: kind == "identity" ? String(repeating: "x", count: 4_097) : "first",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U1", senderDisplayName: "Fixture",
            text: kind == "payload" ? String(repeating: "x", count: 10_485_761) : "hello",
            timestamp: kind == "timestamp" ? Date(timeIntervalSince1970: .infinity) : .now, cursor: "first")
        let next = ChannelEnvelope(connectionID: connection.id, externalEventID: "second", address: invalid.address,
            senderID: "U1", senderDisplayName: "Fixture", text: "hello", cursor: "second")
        await service.register(BatchHandoffConnector(envelopes: [invalid, next]))
        let probe = HandoffListenerProbe()
        try await service.start(connectionID: connection.id) { _ in await probe.accepted() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await service.failureWakes().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!(await service.failureWakes().isEmpty))
        #expect(await probe.count == 0)
        #expect(await service.inboundEvents().isEmpty)
        #expect(await service.connections().first?.cursor == nil)
        #expect(try await service.pendingAutomationHandoffs(accountID: "local").isEmpty)
    }
}
