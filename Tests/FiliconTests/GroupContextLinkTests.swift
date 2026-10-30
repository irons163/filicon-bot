import CustomDump
import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Reviewed live group context preferences", .timeLimit(.minutes(1)))
struct GroupContextLinkTests {
    private func link(agent: AgentProfile, conversation: UUID = UUID(), group: UUID = UUID()) throws -> GroupContextLink {
        try .init(accountID: "local", conversationID: conversation, agentID: agent.id, groupID: group,
                  memberIDs: [agent.id], identityDigest: GroupContextLink.digest(profile: agent, reasoning: .disabled))
    }
    @Test func preferencesPersistWithoutCopyingPersonaOrHistoryAndSaveFailuresKeepTheOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json"), store = try GroupContextLinkStore(url: file)
        let agent = AgentProfile(name: "Member", instructions: "PRIVATE_PERSONA_MUST_NOT_BE_STORED")
        let first = try link(agent: agent)
        try store.save(first, commit: { try $0() })
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("PRIVATE_PERSONA_MUST_NOT_BE_STORED"))
        expectNoDifference(try GroupContextLinkStore(url: file).links(), [first])
        let replacement = try link(agent: agent, conversation: first.conversationID)
        #expect(throws: CancellationError.self) { try store.save(replacement, commit: { _ in throw CancellationError() }) }
        expectNoDifference(store.links(), [first]); expectNoDifference(try Data(contentsOf: file), bytes)
        try FileManager.default.moveItem(at: file, to: root.appending(path: "backup.json"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.save(replacement, commit: { try $0() }) }
        #expect(throws: (any Error).self) { try store.remove(first) }
        expectNoDifference(store.links(), [first])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: root.appending(path: "backup.json"), to: file)
        try store.save(replacement, commit: { try $0() })
        expectNoDifference(store.links(), [replacement])
        try store.remove(first); expectNoDifference(store.links(), [replacement])
        try store.remove(replacement); expectNoDifference(try GroupContextLinkStore(url: file).links(), [])
    }

    @Test func malformedAndOverCapacityPreferencesFailClosedWithoutEvictingConsent() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json"), store = try GroupContextLinkStore(url: file)
        let agent = AgentProfile(name: "Member")
        for _ in 0..<50 { try store.save(link(agent: agent), commit: { try $0() }) }
        let before = store.links(), bytes = try Data(contentsOf: file)
        #expect(throws: GroupContextLinkError.full) { try store.save(link(agent: agent), commit: { try $0() }) }
        expectNoDifference(store.links(), before); expectNoDifference(try Data(contentsOf: file), bytes)
        try store.save(link(agent: agent, conversation: before[0].conversationID), commit: { try $0() })
        #expect(store.links().count == 50)
        let one = try link(agent: agent)
        struct State: Encodable { let schemaVersion: Int; let links: [GroupContextLink] }
        for state in [State(schemaVersion: 2, links: [one]), State(schemaVersion: 1, links: [one, one])] {
            try JSONEncoder().encode(state).write(to: file)
            #expect(throws: (any Error).self) { try GroupContextLinkStore(url: file) }
        }
        let valid = try JSONEncoder().encode(State(schemaVersion: 1, links: [one]))
        let string = String(decoding: valid, as: UTF8.self).replacingOccurrences(of: one.identityDigest, with: "INVALID")
        try Data(string.utf8).write(to: file)
        #expect(throws: GroupContextLinkError.invalid) { try GroupContextLinkStore(url: file) }
    }

    @Test func independentStoresDoNotRestoreARevokedLinkOrLoseOtherLinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-independent-stores-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json")
        let first = try GroupContextLinkStore(url: file), second = try GroupContextLinkStore(url: file)
        let agent = AgentProfile(name: "Member"), a = try link(agent: agent), b = try link(agent: agent)
        try first.save(a, commit: { try $0() })
        try second.save(b, commit: { try $0() })
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([a, b]))
        try first.remove(a)
        let c = try link(agent: agent)
        try second.save(c, commit: { try $0() })
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([b, c]))
        let replacement = try link(agent: agent, conversation: b.conversationID)
        try first.save(replacement, commit: { try $0() })
        try second.remove(b)
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([replacement, c]))
    }

    @Test func authorityScopesRemoveOnlyMatchingFreshDurableLinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-scoped-remove-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json"), first = try GroupContextLinkStore(url: file)
        let second = try GroupContextLinkStore(url: file), owner = AgentProfile(name: "Owner"), peer = AgentProfile(name: "Peer")
        let groupA = UUID(), groupB = UUID()
        let a = try link(agent: owner, group: groupA), b = try link(agent: owner, group: groupB)
        let c = try link(agent: peer, group: groupA), d = try link(agent: peer, group: groupB)
        for value in [a, b, c, d] { try first.save(value, commit: { try $0() }) }
        expectNoDifference(Set(try second.removeAll(matching: .group(groupA))), Set([a, c]))
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([b, d]))
        expectNoDifference(try first.removeAll(matching: .agent(owner.id)), [b])
        expectNoDifference(try second.removeAll(matching: .conversation(d.conversationID)), [d])
        expectNoDifference(try GroupContextLinkStore(url: file).links(), [])
    }

    @Test func reviewRevisionSurvivesRestartAndRejectsStaleConsentWithoutDeletingOtherLinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-review-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json"), first = try GroupContextLinkStore(url: file)
        let second = try GroupContextLinkStore(url: file), owner = AgentProfile(name: "Owner")
        let reviewed = try link(agent: owner), other = try link(agent: owner)
        let revision = try first.currentReviewRevision()
        try second.save(other, commit: { try $0() })
        expectNoDifference(try second.removeAll(matching: .group(UUID())), [])
        let after = try GroupContextLinkStore(url: file)
        #expect(try after.currentReviewRevision() != revision)
        #expect(throws: GroupContextLinkError.invalid) {
            try first.saveReviewed(reviewed, expectedRevision: revision, commit: { try $0() })
        }
        expectNoDifference(try GroupContextLinkStore(url: file).links(), [other])
        let fresh = try after.currentReviewRevision()
        try after.saveReviewed(reviewed, expectedRevision: fresh, commit: { try $0() })
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([other, reviewed]))
    }

    @Test func authorityMutationBlocksNewReviewsAndSavesUntilReleased() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-mutation-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json")
        let first = try GroupContextLinkStore(url: file), second = try GroupContextLinkStore(url: file)
        let agent = AgentProfile(name: "Member"), old = try link(agent: agent), unrelated = try link(agent: agent)
        try first.save(old, commit: { try $0() }); try first.save(unrelated, commit: { try $0() })
        let revision = try second.currentReviewRevision()
        let mutation = try first.beginAuthorityMutation(matching: .conversation(old.conversationID))
        expectNoDifference(mutation.removed, [old])
        #expect(throws: GroupContextLinkError.unavailable) { try second.currentReviewRevision() }
        #expect(throws: GroupContextLinkError.unavailable) {
            try second.saveReviewed(old, expectedRevision: revision, commit: { try $0() })
        }
        #expect(throws: GroupContextLinkError.unavailable) { try second.beginAuthorityMutation(matching: .agent(agent.id)) }
        mutation.fence.close(); mutation.fence.close()
        #expect(throws: GroupContextLinkError.invalid) {
            try second.saveReviewed(old, expectedRevision: revision, commit: { try $0() })
        }
        let fresh = try second.currentReviewRevision()
        try second.saveReviewed(old, expectedRevision: fresh, commit: { try $0() })
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([old, unrelated]))
    }

    @Test func anotherProcessHoldingThePreferenceLockFailsWithoutChangingConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-held-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json"), store = try GroupContextLinkStore(url: file)
        let agent = AgentProfile(name: "Member"), original = try link(agent: agent)
        try store.save(original, commit: { try $0() })
        let before = try Data(contentsOf: file), marker = root.appending(path: "ready")
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
fcntl.flock(fd, fcntl.LOCK_EX)
with open(sys.argv[2], 'w') as marker: marker.write('ready')
sys.stdin.buffer.read(1)
""", file.path + ".lock", marker.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "C"]
        process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        let next = try link(agent: agent)
        #expect(throws: GroupContextLinkError.unavailable) { try store.save(next, commit: { try $0() }) }
        #expect(throws: GroupContextLinkError.unavailable) { try store.remove(original) }
        #expect(throws: GroupContextLinkError.unavailable) { try store.removeAll(matching: .agent(agent.id)) }
        expectNoDifference(try Data(contentsOf: file), before)
        expectNoDifference(store.links(), [original])
        process.terminate()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        try store.save(next, commit: { try $0() })
        expectNoDifference(Set(try GroupContextLinkStore(url: file).links()), Set([original, next]))
    }

    @Test func unsafePreferenceLockDoesNotTouchItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-unsafe-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "links.json"), target = root.appending(path: "private")
        let privateBytes = Data("PRIVATE".utf8); try privateBytes.write(to: target)
        try FileManager.default.createSymbolicLink(atPath: file.path + ".lock", withDestinationPath: target.path)
        let store = try GroupContextLinkStore(url: file), agent = AgentProfile(name: "Member")
        #expect(throws: GroupContextLinkError.unavailable) { try store.save(link(agent: agent), commit: { try $0() }) }
        #expect(throws: GroupContextLinkError.unavailable) { try store.removeAll(matching: .agent(agent.id)) }
        expectNoDifference(try Data(contentsOf: target), privateBytes)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func latestTextIsFreshBoundedAndReadOnlyAndRequiresCurrentMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-snapshot-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Engineer"), outsider = try await agents.create(name: "Other")
        let file = root.appending(path: "groups.json"), groups = try GroupService(agents: agents, storeURL: file)
        let group = try await groups.create(name: "Source", memberIDs: [member.id])
        #expect(try await groups.latestTextContext(groupID: group.id, memberID: member.id) == nil)
        for index in 0..<45 { _ = try await groups.postUserMessage("TEXT_\(index)", groupID: group.id) }
        let before = try Data(contentsOf: file), read = try await groups.unreadState(groupID: group.id)
        let first = try #require(try await groups.latestTextContext(groupID: group.id, memberID: member.id))
        let durable = try await groups.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: [member.id])
        expectNoDifference(durable, first)
        expectNoDifference(first.entries.map(\.text), (5..<45).map { "TEXT_\($0)" })
        expectNoDifference(first.omittedMessageCount, 5)
        expectNoDifference(try Data(contentsOf: file), before)
        let afterRead = try await groups.unreadState(groupID: group.id); expectNoDifference(afterRead, read)
        await #expect(throws: (any Error).self) { try await groups.latestTextContext(groupID: group.id, memberID: outsider.id) }
        _ = try await groups.postUserMessage("FRESH_TEXT", groupID: group.id)
        let second = try #require(try await groups.latestTextContext(groupID: group.id, memberID: member.id))
        expectNoDifference(second.entries.last?.text, "FRESH_TEXT")
        let scope = AgentWorkflowExecutionScope()
        let membership = try await groups.leaseReadState(groupID: group.id)
        let lease = try membership.executionLease(inheriting: scope.capture())
        try await groups.updateMembers(groupID: group.id, memberIDs: [member.id, outsider.id])
        try await groups.updateMembers(groupID: group.id, memberIDs: [member.id])
        #expect(!lease.isActive)
    }

    @Test func transportBudgetIncludesTheGroupTitleAndOmissionMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-bytes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let file = root.appending(path: "groups.json"), groups = try GroupService(agents: agents, storeURL: file)
        let group = try await groups.create(name: String(repeating: "\u{1F98A}", count: 100), memberIDs: [member.id])
        let tiny = try GroupChatExcerpt(sourceTitle: "", role: .user, text: "x")
        let overhead = try JSONEncoder().encode(Array(repeating: tiny, count: 16)).count - 16
        let text = String(repeating: "x", count: (64_000 - overhead) / 16)
        var anchor: UUID?
        for _ in 0..<16 { anchor = try await groups.postUserMessage(text, groupID: group.id).id }
        let original = try await groups.forkContext(groupID: group.id, through: try #require(anchor))
        try #require(try JSONEncoder().encode(original).count > 64_000)
        let bytes = try Data(contentsOf: file)
        let bounded = try #require(try await groups.latestTextContext(groupID: group.id, memberID: member.id))
        let durable = try await groups.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: [member.id])
        expectNoDifference(durable, bounded)
        #expect(try JSONEncoder().encode(bounded).count <= 64_000)
        expectNoDifference(bounded.entries, Array(original.entries.suffix(15)))
        expectNoDifference(bounded.omittedMessageCount, original.omittedMessageCount + 1)
        expectNoDifference(try Data(contentsOf: file), bytes)
        let branch = try await groups.fork(source: group, name: "New linked branch", context: original, commit: { try $0() })
        let empty = await groups.messages(groupID: branch.id); expectNoDifference(empty, [])
        let branchBytes = try Data(contentsOf: file)
        let inherited = try #require(try await groups.latestTextContext(groupID: branch.id, memberID: member.id))
        expectNoDifference(inherited.sourceGroupName, branch.name)
        #expect(try JSONEncoder().encode(inherited).count <= 64_000)
        expectNoDifference(inherited.entries, Array(original.entries.suffix(15)))
        expectNoDifference(try Data(contentsOf: file), branchBytes)
    }

    @Test(arguments: ["plain", "inherited", "saturated"])
    func latestSnapshotCountsExcludedMessagesAfterItsLastShareableText(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-tail-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let file = root.appending(path: "groups.json"), groups = try GroupService(agents: agents, storeURL: file)
        let source = try await groups.create(name: "Source", memberIDs: [member.id])
        let anchor = try await groups.postUserMessage("VISIBLE_TEXT", groupID: source.id)
        let group: AgentGroup
        if mode != "plain" {
            var original = try await groups.forkContext(groupID: source.id, through: anchor.id)
            if mode == "saturated" {
                original = try .init(sourceGroupName: original.sourceGroupName, entries: original.entries, omittedMessageCount: 999_999)
            }
            group = try await groups.fork(source: source, name: "Branch", context: original, commit: { try $0() })
        } else { group = source }
        let privateExcerpt = try GroupChatExcerpt(sourceTitle: "Private chat", role: .user, text: "PRIVATE_EXCERPT")
        for _ in 0..<2 {
            _ = try await groups.postUserMessage("EXCLUDED_REQUEST", groupID: group.id, sharedExcerpt: privateExcerpt)
        }
        let before = try Data(contentsOf: file)
        let context = try #require(try await groups.latestTextContext(groupID: group.id, memberID: member.id))
        let durable = try await groups.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: [member.id])
        expectNoDifference(durable, context)
        expectNoDifference(context.entries.map(\.text), ["VISIBLE_TEXT"])
        expectNoDifference(context.omittedMessageCount, mode == "saturated" ? 1_000_000 : 2)
        #expect(!String(reflecting: context).contains("PRIVATE_EXCERPT"))
        expectNoDifference(try Data(contentsOf: file), before)
        let reopened = try GroupService(agents: agents, storeURL: file)
        let reloaded = try #require(try await reopened.latestTextContext(groupID: group.id, memberID: member.id))
        expectNoDifference(reloaded, context)
        _ = try await groups.postUserMessage("NEW_VISIBLE_TEXT", groupID: group.id)
        let later = try #require(try await groups.latestTextContext(groupID: group.id, memberID: member.id))
        expectNoDifference(later.entries.map(\.text), ["VISIBLE_TEXT", "NEW_VISIBLE_TEXT"])
        expectNoDifference(later.omittedMessageCount, mode == "saturated" ? 1_000_000 : 2)
    }

    @Test func durableSnapshotRejectsChangedAudienceAndDoesNotWriteTheRoom() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-durable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member"), peer = try await agents.create(name: "Peer")
        let file = root.appending(path: "groups.json"), first = try GroupService(agents: agents, storeURL: file)
        let group = try await first.create(name: "Source", memberIDs: [member.id, peer.id])
        let second = try GroupService(agents: agents, storeURL: file)
        _ = try await second.postUserMessage("FRESH_DURABLE_TEXT", groupID: group.id)
        let bytes = try Data(contentsOf: file)
        let context = try #require(try await first.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: group.memberIDs))
        expectNoDifference(context.entries.map(\.text), ["FRESH_DURABLE_TEXT"])
        expectNoDifference(try Data(contentsOf: file), bytes)
        try await second.updateMembers(groupID: group.id, memberIDs: [member.id])
        await #expect(throws: (any Error).self) {
            try await first.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: group.memberIDs)
        }
        try Data("invalid".utf8).write(to: file, options: .atomic)
        await #expect(throws: (any Error).self) {
            try await first.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: group.memberIDs)
        }
    }
}
