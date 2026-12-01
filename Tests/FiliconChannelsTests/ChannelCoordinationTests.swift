import Darwin
import Foundation
import Testing
@testable import FiliconChannels

private actor CoordinatedSendGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var observer: CheckedContinuation<Void, Never>?
    private(set) var count = 0
    func send() async {
        count += 1; observer?.resume(); observer = nil
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitForSend() async { if count == 0 { await withCheckedContinuation { observer = $0 } } }
    func release() { for waiter in waiters { waiter.resume() }; waiters = [] }
}

private struct CoordinatedConnector: ChannelConnector {
    let gate: CoordinatedSendGate
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Offline fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { .init { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        await gate.send()
    }
}

private struct CoordinatedProfileConnector: ChannelConnector {
    let gate: CoordinatedSendGate
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Offline profile fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { .init { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("This test must not send")
    }
    func profile(connection: ChannelConnection) async throws -> ChannelProfile? {
        await gate.send()
        return .init(id: "fixture", displayName: "Fixture")
    }
}

private final class CoordinationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var wasSet: Bool { lock.withLock { value } }
}

@Suite("Channel storage cross-process coordination", .timeLimit(.minutes(1)))
struct ChannelCoordinationTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appending(path: "filicon-channel-cas-\(UUID())") }
    private func connection(_ name: String, agent: UUID? = nil) -> ChannelConnection {
        .init(connectorID: "slack", displayName: name, secretReference: "keychain://channels/test-only", agentID: agent)
    }

    @Test func staleInstanceCannotEraseAnotherConnectionAndCanRetry() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let first = try ChannelService(storeURL: file), second = try ChannelService(storeURL: file)
        let one = connection("One"), two = connection("Two")
        try await first.saveConnection(one)
        await #expect(throws: (any Error).self) { try await second.saveConnection(two) }
        let afterConflict = try ChannelService(storeURL: file)
        #expect(await afterConflict.connections().map(\.id) == [one.id])
        try await second.saveConnection(two)
        let reopened = try ChannelService(storeURL: file)
        #expect(Set(await reopened.connections().map(\.id)) == Set([one.id, two.id]))
    }

    @Test func restoredConfigurationDoesNotReviveOldSnapshot() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), original = connection("Original")
        let first = try ChannelService(storeURL: file)
        try await first.saveConnection(original)
        let stale = try ChannelService(storeURL: file)
        var changed = original; changed.displayName = "Temporary"
        try await first.saveConnection(changed); try await first.saveConnection(original)
        await #expect(throws: (any Error).self) { try await stale.saveConnection(connection("Stale")) }
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().map(\.id) == [original.id])
    }

    @Test func simultaneousWritersCannotBothCommitAnEmptySnapshot() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let first = try ChannelService(storeURL: file), second = try ChannelService(storeURL: file)
        let one = connection("One"), two = connection("Two")
        func attempt(_ service: ChannelService, connection: ChannelConnection) async -> Bool {
            do { try await service.saveConnection(connection); return true } catch { return false }
        }
        async let a = attempt(first, connection: one)
        async let b = attempt(second, connection: two)
        let results = await [a, b]
        #expect(results.filter { $0 }.count == 1)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().count == 1)
        if !results[0] { try await first.saveConnection(one) }
        if !results[1] { try await second.saveConnection(two) }
        let final = try ChannelService(storeURL: file)
        #expect(Set(await final.connections().map(\.id)) == Set([one.id, two.id]))
    }

    @Test func simultaneousInboundEventsMergeWithoutRetargeting() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own)
        let second = try ChannelService(storeURL: file)
        func envelope(_ id: String) -> ChannelEnvelope {
            .init(connectionID: own.id, externalEventID: id, address: .init(platform: "slack", channelID: "test"),
                senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        }
        let one = envelope("one"), two = envelope("two")
        async let a = first.ingest(one)
        async let b = second.ingest(two)
        let results = try await [a, b]
        #expect(results == [true, true])
        let reopened = try ChannelService(storeURL: file)
        #expect(Set(await reopened.inboundEvents().map(\.externalEventID)) == Set(["one", "two"]))
    }

    @Test func liveSendSurvivesAnotherInstanceAndItsUnrelatedWrite() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate()
        let first = try ChannelService(storeURL: file), own = connection("Own")
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let delivery = try await first.enqueue(.init(text: "Fixture"), to: .init(platform: "slack", channelID: "test"), connectionID: own.id)
        let send = Task { await first.flush() }
        await gate.waitForSend()
        let second = try ChannelService(storeURL: file)
        await second.register(CoordinatedConnector(gate: gate))
        #expect(await second.delivery(id: delivery.id)?.status == .sending)
        if await second.delivery(id: delivery.id)?.status == .sending { await second.flush() }
        #expect(await gate.count == 1)
        let unrelated = connection("Unrelated")
        try await second.saveConnection(unrelated)
        await gate.release(); await send.value
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.delivery(id: delivery.id)?.status == .delivered)
        #expect(Set(await reopened.connections().map(\.id)) == Set([own.id, unrelated.id]))
    }

    @Test func simultaneousFlushesAdmitOnlyOneLiveSend() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate()
        let first = try ChannelService(storeURL: file), own = connection("Own")
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let delivery = try await first.enqueue(.init(text: "Fixture"), to: .init(platform: "slack", channelID: "test"), connectionID: own.id)
        let second = try ChannelService(storeURL: file)
        await second.register(CoordinatedConnector(gate: gate))
        async let a: Void = first.flush()
        async let b: Void = second.flush()
        await gate.waitForSend()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await gate.count == 1)
        await gate.release(); _ = await (a, b)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.delivery(id: delivery.id)?.status == .delivered)
    }

    @Test func liveInboundSurvivesAnotherInstanceAndItsUnrelatedWrite() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let second = try ChannelService(storeURL: file)
        #expect(await second.inboundRuns().first?.status == .running)
        let unrelated = connection("Unrelated")
        try await second.saveConnection(unrelated)
        try await first.finishInbound(run, status: .completed, at: .now)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundRuns().first?.status == .completed)
        #expect(Set(await reopened.connections().map(\.id)) == Set([own.id, unrelated.id]))
    }

    @Test func rejectedConfigurationWriteDoesNotCancelLiveInbound() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let flag = CoordinationFlag()
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: { flag.set() })
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let other = try ChannelService(storeURL: file)
        try await other.saveConnection(connection("Unrelated"))
        await #expect(throws: ChannelServiceError.concurrentUpdate) { try await first.setConnectionEnabled(id: own.id, enabled: false) }
        #expect(!flag.wasSet)
        #expect(await first.isInboundCurrent(admission, run: run))
    }

    @Test func externalConfigurationChangeRevokesInboundValidation() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let other = try ChannelService(storeURL: file)
        try await other.setConnectionEnabled(id: own.id, enabled: false)
        #expect(!(await first.isInboundCurrent(admission, run: run)))
        try await first.finishInbound(run, status: .completed, at: .now)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundRuns().first?.status == .cancelled)
    }

    @Test func staleConfigurationCannotWriteCredential() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), flag = CoordinationFlag()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: UUID())
        try await first.saveConnection(own)
        let other = try ChannelService(storeURL: file)
        try await other.setConnectionEnabled(id: own.id, enabled: false)
        await #expect(throws: (any Error).self) {
            _ = try await first.commitCredential(connectionID: own.id) { _ in flag.set(); return (true, true) }
        }
        #expect(!flag.wasSet)
    }

    @Test func credentialVerificationCannotReviveAfterExternalConfigurationCycle() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedProfileConnector(gate: gate))
        let verify = Task { try await first.verifyOwnCredential(agentID: owner, accountID: "local", platform: "slack") }
        await gate.waitForSend()
        let other = try ChannelService(storeURL: file)
        try await other.setConnectionEnabled(id: own.id, enabled: false)
        try await other.setConnectionEnabled(id: own.id, enabled: true)
        await gate.release()
        #expect(try await verify.value == "stale")
    }

    @Test func credentialChangePreservesCompletedInboundSourceButRevokesOldPublication() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let conversation = UUID(), message = UUID()
        let run = try await first.claimInbound(admission, conversationID: conversation, runID: UUID(), messageID: message, at: .now)
        try await first.finishInbound(run, status: .completed, at: .now)
        let proposal = try await first.proposePublication(agentID: owner, accountID: "local", outbound: .init(text: "Approved"),
            to: .init(platform: "slack", channelID: "test"))
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: own.id) { _ in (true, true) }
        let source = try await first.inboundCardEnvelope(runID: run.id, messageID: message, conversationID: conversation,
            accountID: "local", agentID: owner)
        #expect(source.id == envelope.id)
        await #expect(throws: ChannelPublicationError.stale) {
            _ = try await first.enqueueApprovedPublication(proposal, lifetime: .init(), idempotencyKey: UUID())
        }
        #expect(await first.deliveries().isEmpty)
    }

    @Test func credentialChangeRevokesAlreadyQueuedPublicationAcrossInstances() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let proposal = try await first.proposePublication(agentID: owner, accountID: "local", outbound: .init(text: "Approved"),
            to: .init(platform: "slack", channelID: "test"))
        let queued = try await first.enqueueApprovedPublication(proposal, lifetime: .init(), idempotencyKey: UUID())
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: own.id) { _ in (true, true) }
        await first.flush()
        #expect(await gate.count == 0)
        #expect(await first.delivery(id: queued.id)?.status == .deadLetter)
    }

    @Test(arguments: [false, true]) func sharedCredentialChangeRevokesOtherConnectionsPublication(refreshAlias: Bool) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), owner = UUID()
        let first = try ChannelService(storeURL: file)
        var own = connection("Own", agent: owner), shared = connection("Shared", agent: UUID())
        if refreshAlias { own.authKind = .oauth; shared.secretReference += ".refresh" }
        try await first.saveConnection(own); try await first.saveConnection(shared)
        await first.register(CoordinatedConnector(gate: CoordinatedSendGate()))
        let proposal = try await first.proposePublication(agentID: owner, accountID: "local", outbound: .init(text: "Approved"),
            to: .init(platform: "slack", channelID: "test"))
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: shared.id) { _ in (true, true) }
        _ = try await first.verifiedSnapshot()
        await #expect(throws: ChannelPublicationError.stale) {
            _ = try await first.enqueueApprovedPublication(proposal, lifetime: .init(), idempotencyKey: UUID())
        }
        #expect(await first.deliveries().isEmpty)
    }

    @Test(arguments: [false, true]) func sharedCredentialChangeCancelsOtherConnectionsActiveInbound(refreshAlias: Bool) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), owner = UUID()
        let first = try ChannelService(storeURL: file)
        var own = connection("Own", agent: owner), shared = connection("Shared", agent: UUID())
        if refreshAlias { own.authKind = .oauth; shared.secretReference += ".refresh" }
        try await first.saveConnection(own); try await first.saveConnection(shared)
        await first.register(CoordinatedConnector(gate: CoordinatedSendGate()))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: shared.id) { _ in (true, true) }
        #expect(!(await first.isInboundCurrent(admission, run: run)))
        try await first.finishInbound(run, status: .completed, at: .now)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundRuns().first?.status == .cancelled)
    }

    @Test func unrelatedCredentialChangePreservesPublication() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), owner = UUID()
        let first = try ChannelService(storeURL: file)
        let own = connection("Own", agent: owner)
        var otherConnection = connection("Other", agent: UUID()); otherConnection.secretReference += "-other"
        try await first.saveConnection(own); try await first.saveConnection(otherConnection)
        await first.register(CoordinatedConnector(gate: CoordinatedSendGate()))
        let proposal = try await first.proposePublication(agentID: owner, accountID: "local", outbound: .init(text: "Approved"),
            to: .init(platform: "slack", channelID: "test"))
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: otherConnection.id) { _ in (true, true) }
        _ = try await first.verifiedSnapshot()
        _ = try await first.enqueueApprovedPublication(proposal, lifetime: .init(), idempotencyKey: UUID())
        #expect(await first.deliveries().count == 1)
    }

    @Test func retiredCredentialCleanupSurvivesRestartAndPreventsReuse() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let first = try ChannelService(storeURL: file)
        let one = connection("One"), two = connection("Two")
        try await first.saveConnection(one); try await first.saveConnection(two)
        let stale = try ChannelService(storeURL: file)
        try await first.removeConnectionAndRetireCredentials(id: one.id)
        #expect(try await first.pendingCredentialCleanup().isEmpty)
        try await first.removeConnectionAndRetireCredentials(id: two.id)
        let reopened = try ChannelService(storeURL: file)
        #expect(try await reopened.pendingCredentialCleanup() == [one.secretReference])
        await #expect(throws: (any Error).self) { try await stale.saveConnection(connection("Stale")) }
        await #expect(throws: ChannelServiceError.invalidConnection) { try await stale.saveConnection(connection("Reused")) }
        try await reopened.acknowledgeCredentialCleanup(one.secretReference)
        let again = try ChannelService(storeURL: file)
        #expect(try await again.pendingCredentialCleanup().isEmpty)
        await #expect(throws: ChannelServiceError.invalidConnection) { try await again.saveConnection(connection("Reused")) }
    }

    @Test func credentialCleanupTracksOAuthAliasesIndependently() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let service = try ChannelService(storeURL: file)
        var oauth = connection("OAuth"), alias = connection("Alias")
        oauth.authKind = .oauth; alias.secretReference += ".refresh"
        try await service.saveConnection(oauth); try await service.saveConnection(alias)
        try await service.removeConnectionAndRetireCredentials(id: oauth.id)
        #expect(try await service.pendingCredentialCleanup() == [oauth.secretReference])
        try await service.removeConnectionAndRetireCredentials(id: alias.id)
        #expect(Set(try await service.pendingCredentialCleanup()) == Set([oauth.secretReference, alias.secretReference]))
    }

    @Test func failedCreationRetiresOnlyUnreferencedCredentials() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        var existing = connection("Existing"); existing.authKind = .oauth
        try await service.saveConnection(existing)
        let stale = try ChannelService(storeURL: file)
        let unused = "keychain://channels/unused"
        try await service.retireUnreferencedCredentials([existing.secretReference, existing.secretReference + ".refresh", unused])
        #expect(try await service.pendingCredentialCleanup() == [unused])
        #expect(await service.connections().map(\.id) == [existing.id])
        var replacement = connection("Replacement"); replacement.secretReference = unused
        await #expect(throws: (any Error).self) { try await stale.saveConnection(replacement) }
        await #expect(throws: ChannelServiceError.invalidConnection) { try await stale.saveConnection(replacement) }
        try await service.acknowledgeCredentialCleanup(unused)
        #expect(try await service.pendingCredentialCleanup().isEmpty)
    }

    @Test func liveCreationIsProtectedAndPublishedAcrossUnrelatedWrites() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), first = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = connection("Own"), lease = try await first.beginConnectionCreation(own)
        let other = try ChannelService(storeURL: file)
        #expect(try await other.pendingCredentialCleanup().isEmpty)
        await #expect(throws: ChannelServiceError.invalidConnection) { try await other.saveConnection(connection("Collision")) }
        try await other.retireUnreferencedCredentials([own.secretReference])
        #expect(try await other.pendingCredentialCleanup().isEmpty)
        var unrelated = connection("Unrelated"); unrelated.secretReference += "-unrelated"
        try await other.saveConnection(unrelated)
        #expect(try await first.publishCreatedConnection(lease).id == own.id)
        let reopened = try ChannelService(storeURL: file)
        #expect(Set(await reopened.connections().map(\.id)) == Set([own.id, unrelated.id]))
        #expect(try await reopened.pendingCredentialCleanup().isEmpty)
    }

    @Test func simultaneousCreationCannotReserveTheSameCredentialTwice() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let first = try ChannelService(storeURL: file), second = try ChannelService(storeURL: file)
        let one = connection("One"), two = connection("Two")
        func attempt(_ service: ChannelService, _ value: ChannelConnection) async -> ChannelConnectionCreationLease? {
            try? await service.beginConnectionCreation(value)
        }
        async let a = attempt(first, one)
        async let b = attempt(second, two)
        let leases = await [a, b].compactMap { $0 }
        #expect(leases.count == 1)
        let reopened = try ChannelService(storeURL: file)
        #expect(try await reopened.pendingCredentialCleanup().isEmpty)
    }

    @Test(arguments: [false, true]) func abandonedCreationRetiresEveryCredential(oauth: Bool) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), first = try ChannelService(storeURL: root.appending(path: "channels.json"))
        var own = connection("Own"); own.authKind = oauth ? .oauth : .botToken
        var lease: ChannelConnectionCreationLease? = try await first.beginConnectionCreation(own)
        #expect(lease != nil)
        let observer = try ChannelService(storeURL: file)
        #expect(try await observer.pendingCredentialCleanup().isEmpty)
        lease = nil
        let expected: Set<String> = oauth ? [own.secretReference, own.secretReference + ".refresh"] : [own.secretReference]
        #expect(Set(try await observer.pendingCredentialCleanup()) == expected)
        await #expect(throws: ChannelServiceError.invalidConnection) { try await observer.saveConnection(own) }
    }

    @Test func cancelledCreationCannotPublishAndCanBeRetired() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = connection("Own"), lease = try await service.beginConnectionCreation(own)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.publishCreatedConnection(lease)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await service.connections().isEmpty)
        try await service.cancelConnectionCreation(lease)
        #expect(try await service.pendingCredentialCleanup() == [own.secretReference])
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().isEmpty)
    }

    @Test func creationFenceMustActuallyCommitAndCannotCommitTwice() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = connection("Own"), lease = try await service.beginConnectionCreation(own)
        await #expect(throws: CancellationError.self) { try await service.publishCreatedConnection(lease, commit: { _ in }) }
        #expect(await service.connections().isEmpty)
        await #expect(throws: CancellationError.self) {
            try await service.publishCreatedConnection(lease, commit: { operation in try operation(); try operation() })
        }
        #expect(await service.connections().map(\.id) == [own.id])
        #expect(try await service.pendingCredentialCleanup().isEmpty)
    }

    @Test func cancelledPublicationWaitingForStoreLockDoesNotCommit() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = connection("Own"), lease = try await service.beginConnectionCreation(own)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'a+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        """, root.appending(path: ".channels.json.lock").path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
        try #require(Darwin.poll(&descriptor, 1, 5_000) > 0)
        #expect(try output.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
        let publishing = Task { try await service.publishCreatedConnection(lease) }
        try await Task.sleep(for: .milliseconds(100))
        publishing.cancel()
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        await #expect(throws: CancellationError.self) { try await publishing.value }
        #expect(await service.connections().isEmpty)
        try await service.cancelConnectionCreation(lease)
        #expect(try await service.pendingCredentialCleanup() == [own.secretReference])
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().isEmpty)
    }

    @Test func creationOwnerProcessExitTriggersRecoveryInExistingInstance() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), first = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = connection("Own"), lease = try await first.beginConnectionCreation(own), externalOwner = UUID()
        let ownerFile = root.appending(path: ".channels.json.owners").appending(path: "\(externalOwner.uuidString).lock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('D'); sys.stdout.flush()
        """, ownerFile.path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        let processID = process.processIdentifier
        var completed = false
        defer { try? input.fileHandleForWriting.close(); if !completed && process.isRunning { process.terminate() } }
        func signal() throws -> Data? {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            try #require(Darwin.poll(&descriptor, 1, 5_000) > 0)
            return try output.fileHandleForReading.read(upToCount: 1)
        }
        #expect(try signal() == Data("R".utf8))
        try ChannelStoreLock.withLock(file) {
            var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var creations = try #require(raw["pendingConnectionCreations"] as? [String: [String: Any]])
            var entry = try #require(creations.values.first)
            entry["ownerID"] = externalOwner.uuidString
            creations = [externalOwner.uuidString: entry]
            raw["pendingConnectionCreations"] = creations; raw["storeRevision"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: raw).write(to: file, options: .atomic)
        }
        let observer = try ChannelService(storeURL: file)
        #expect(try await observer.pendingCredentialCleanup().isEmpty)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try signal() == Data("D".utf8))
        let deadline = ContinuousClock.now + .seconds(5)
        var exited = false
        while ContinuousClock.now < deadline {
            if Darwin.kill(processID, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(exited, "The isolated owner process did not exit")
        completed = true
        #expect(try await observer.pendingCredentialCleanup() == [own.secretReference])
        await #expect(throws: ChannelServiceError.concurrentUpdate) { try await first.publishCreatedConnection(lease) }
    }

    @Test func credentialChangeCannotFinishOldInboundAsSuccessful() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let other = try ChannelService(storeURL: file)
        _ = try await other.commitCredential(connectionID: own.id) { _ in (true, true) }
        #expect(!(await first.isInboundCurrent(admission, run: run)))
        try await first.finishInbound(run, status: .completed, at: .now)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundRuns().first?.status == .cancelled)
    }

    @Test func credentialCommitRechecksStoreAfterHostFenceIsAcquired() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), flag = CoordinationFlag()
        let service = try ChannelService(storeURL: file), own = connection("Own", agent: UUID())
        try await service.saveConnection(own)
        await #expect(throws: ChannelServiceError.concurrentUpdate) {
            _ = try await service.commitCredential(connectionID: own.id, commit: { operation in
                try ChannelStoreLock.withLock(file) {
                    var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                    var connections = try #require(raw["connections"] as? [[String: Any]])
                    connections[0]["enabled"] = false; raw["connections"] = connections
                    var revisions = try #require(raw["publicationRevisions"] as? [String: String])
                    revisions[own.id.uuidString] = UUID().uuidString; raw["publicationRevisions"] = revisions
                    raw["storeRevision"] = UUID().uuidString
                    try JSONSerialization.data(withJSONObject: raw).write(to: file, options: .atomic)
                }
                try operation()
            }) { _ in flag.set(); return (true, true) }
        }
        #expect(!flag.wasSet)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().first?.enabled == false)
    }

    @Test func hostFenceCannotClaimAnUnexecutedCredentialWrite() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), flag = CoordinationFlag()
        let service = try ChannelService(storeURL: file), own = connection("Own", agent: UUID())
        try await service.saveConnection(own)
        await #expect(throws: CancellationError.self) {
            _ = try await service.commitCredential(connectionID: own.id, commit: { _ in }) { _ in
                flag.set(); return (true, true)
            }
        }
        #expect(!flag.wasSet)
    }

    @Test func independentOwnerExitIsRecoveredWithoutRestartingObserver() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), gate = CoordinatedSendGate(), owner = UUID()
        let first = try ChannelService(storeURL: file), own = connection("Own", agent: owner)
        try await first.saveConnection(own); await first.register(CoordinatedConnector(gate: gate))
        let envelope = ChannelEnvelope(connectionID: own.id, externalEventID: "event", address: .init(platform: "slack", channelID: "test"),
            senderID: "sender", senderDisplayName: "Sender", text: "Review", timestamp: .now)
        #expect(try await first.ingest(envelope))
        let admission = try await first.prepareInbound(envelope, accountID: "local", invalidate: {})
        let run = try await first.claimInbound(admission, conversationID: UUID(), runID: UUID(), messageID: UUID(), at: .now)
        let externalOwner = UUID()
        let ownerFile = root.appending(path: ".channels.json.owners").appending(path: "\(externalOwner.uuidString).lock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('D'); sys.stdout.flush()
        """, ownerFile.path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        let processID = process.processIdentifier
        var completed = false
        defer { try? input.fileHandleForWriting.close(); if !completed && process.isRunning { process.terminate() } }
        func signal() throws -> Data? {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            try #require(Darwin.poll(&descriptor, 1, 5_000) > 0, "Timed out waiting for the isolated process")
            return try output.fileHandleForReading.read(upToCount: 1)
        }
        #expect(try signal() == Data("R".utf8))
        try ChannelStoreLock.withLock(file) {
            var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var owners = try #require(raw["activityOwners"] as? [String: String])
            owners["inbound:\(run.id.uuidString)"] = externalOwner.uuidString
            raw["activityOwners"] = owners; raw["storeRevision"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: raw).write(to: file, options: .atomic)
        }
        let observer = try ChannelService(storeURL: file)
        #expect(await observer.inboundRuns().first?.status == .running)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try signal() == Data("D".utf8))
        let deadline = ContinuousClock.now + .seconds(5)
        var exited = false
        while ContinuousClock.now < deadline {
            if Darwin.kill(processID, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(exited, "The isolated owner process did not exit")
        completed = true
        await observer.flush()
        #expect(await observer.inboundRuns().first?.status == .interrupted)
    }

    @Test func writerWaitsForIndependentProcessStoreLock() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let service = try ChannelService(storeURL: file), own = connection("Own")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'a+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('D'); sys.stdout.flush()
        """, root.appending(path: ".channels.json.lock").path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        var completed = false
        defer { try? input.fileHandleForWriting.close(); if !completed && process.isRunning { process.terminate() } }
        func signal() throws -> Data? {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            try #require(Darwin.poll(&descriptor, 1, 5_000) > 0, "Timed out waiting for the isolated process")
            return try output.fileHandleForReading.read(upToCount: 1)
        }
        #expect(try signal() == Data("R".utf8))
        let writer = Task { try await service.saveConnection(own) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try signal() == Data("D".utf8)); completed = true
        _ = try await writer.value
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.connections().map(\.id) == [own.id])
    }

    @Test(arguments: ["symlink", "hardlink", "directory"])
    func unsafeStoreLockIsRejected(kind: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = root.appending(path: ".channels.json.lock"), outside = root.appending(path: "outside")
        try Data("untouched".utf8).write(to: outside)
        switch kind {
        case "symlink": try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
        case "hardlink": try #require(Darwin.link(outside.path, lock.path) == 0)
        default: try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        }
        #expect(throws: (any Error).self) { _ = try ChannelService(storeURL: root.appending(path: "channels.json")) }
        #expect(try Data(contentsOf: outside) == Data("untouched".utf8))
    }

    @Test(arguments: ["revision", "owner", "foreign-owner", "cleanup-null", "cleanup-unretired", "retired-live", "retired-duplicate", "creation-null", "creation-owner", "creation-overlap"])
    func damagedCoordinationMetadataCannotBeOverwritten(kind: String) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json")
        let service = try ChannelService(storeURL: file)
        try await service.saveConnection(connection("Own"))
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        switch kind {
        case "revision": raw["storeRevision"] = NSNull()
        case "owner": raw["activityOwners"] = NSNull()
        case "foreign-owner": raw["activityOwners"] = ["delivery:\(UUID().uuidString)": UUID().uuidString]
        case "cleanup-null": raw["pendingCredentialCleanup"] = NSNull()
        case "cleanup-unretired": raw["pendingCredentialCleanup"] = ["keychain://channels/orphan"]
        case "retired-live": raw["retiredCredentialReferences"] = ["keychain://channels/test-only"]
        case "retired-duplicate": raw["retiredCredentialReferences"] = ["keychain://channels/orphan", "keychain://channels/orphan"]
        case "creation-null": raw["pendingConnectionCreations"] = NSNull()
        default:
            let owner = UUID(), proposed = connection("Pending")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proposed))
            let key = kind == "creation-owner" ? UUID().uuidString : owner.uuidString
            raw["pendingConnectionCreations"] = [key: ["ownerID": owner.uuidString, "connection": encoded]]
        }
        let corrupt = try JSONSerialization.data(withJSONObject: raw)
        try corrupt.write(to: file, options: .atomic)
        #expect(throws: ChannelServiceError.invalidEnvelope) { _ = try ChannelService(storeURL: file) }
        await #expect(throws: (any Error).self) { try await service.saveConnection(connection("Unsafe")) }
        #expect(try Data(contentsOf: file) == corrupt)
    }
}
