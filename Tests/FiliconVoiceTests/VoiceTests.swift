import Foundation
import Darwin
import Testing
@testable import FiliconVoice

@MainActor
struct VoiceComposerTests {
    @Test func nativeRecordingPathsAreUniqueAndStayInTheirTemporaryDirectory() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "voice-test", directoryHint: .isDirectory)
        let urls = (0..<32).map { _ in NativeVoiceRecorder.recordingURL(in: directory) }
        #expect(Set(urls).count == urls.count)
        #expect(urls.allSatisfy { $0.deletingLastPathComponent() == directory && $0.pathExtension == "m4a" })
    }

    @Test func enforcesMinimumDurationAndAllowsRetry() async throws {
        let recorder = FixtureRecorder(duration: 0.49)
        let transcriber = FixtureTranscriber(text: "hello")
        let subject = VoiceComposerController(recorder: recorder, transcriber: transcriber, tickNanoseconds: 10_000_000_000)

        subject.startRecording()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()

        #expect(subject.phase == .tooShort(minimum: 0.5))
        #expect(transcriber.calls == 0)
        subject.retry()
        await eventually { subject.isRecording }
        #expect(recorder.startCount == 2)
        subject.cancel()
    }

    @Test func maximumDurationAutomaticallyStopsAndTranscribes() async throws {
        let recorder = FixtureRecorder(duration: 300)
        let transcriber = FixtureTranscriber(text: "system transcript")
        let subject = VoiceComposerController(recorder: recorder, transcriber: transcriber, tickNanoseconds: 10_000_000_000)

        subject.startRecording()
        await eventually { subject.isRecording }
        subject.sample(elapsed: 300, level: 0.75)
        await eventually { subject.phase == .ready }

        #expect(recorder.stopCount == 1)
        #expect(subject.waveformSamples == [0.75])
        #expect(subject.result?.transcript == "system transcript")
        let result = subject.takeResult()
        #expect(result?.recording.duration == 300)
        #expect(subject.phase == .idle)
        try? FileManager.default.removeItem(at: result?.recording.fileURL ?? URL(fileURLWithPath: "/missing"))
    }

    @Test func oldResultCannotConsumeANewerRecording() async throws {
        let recorder = FixtureRecorder(duration: 2)
        let subject = VoiceComposerController(recorder: recorder, transcriber: FixtureTranscriber(text: "transcript"),
            tickNanoseconds: 10_000_000_000)
        subject.startRecording()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()
        await eventually { subject.phase == .ready }
        let oldID = try #require(subject.resultID)
        subject.retry()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()
        await eventually { subject.phase == .ready }
        let newID = try #require(subject.resultID)
        #expect(oldID != newID)
        #expect(subject.takeResult(ifID: oldID) == nil)
        #expect(subject.phase == .ready)
        let result = try #require(subject.takeResult(ifID: newID))
        #expect(result.transcript == "transcript")
        #expect(subject.phase == .idle)
        try? FileManager.default.removeItem(at: result.recording.fileURL)
    }

    @Test func cancellationStopsRecordingAndClearsSamples() async {
        let recorder = FixtureRecorder(duration: 2)
        let subject = VoiceComposerController(recorder: recorder, transcriber: FixtureTranscriber(text: "unused"), tickNanoseconds: 10_000_000_000)
        subject.startRecording()
        await eventually { subject.isRecording }
        subject.sample(elapsed: 1, level: 0.4)
        subject.cancel()

        #expect(recorder.cancelCount == 1)
        #expect(subject.phase == .idle)
        #expect(subject.waveformSamples.isEmpty)
    }

    @Test func cancellingTranscriptionRemovesTemporaryRecording() async {
        let recorder = FixtureRecorder(duration: 2)
        let transcriber = FixtureTranscriber(text: "unused", waitsForCancellation: true)
        let subject = VoiceComposerController(recorder: recorder, transcriber: transcriber, tickNanoseconds: 10_000_000_000)
        subject.startRecording()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()
        await eventually { subject.phase == .transcribing && transcriber.calls == 1 }
        let url = recorder.url

        subject.cancel()
        await eventually { subject.phase == .idle }
        #expect(transcriber.cancelled)
        #expect(url.map { !FileManager.default.fileExists(atPath: $0.path) } == true)
    }

    @Test(arguments: ["cancelled", "failed", "success"])
    func lateOldTranscriptionCannotChangeOrLoseTheNewRecording(outcome: String) async throws {
        let recorder = FixtureRecorder(duration: 2), transcriber = PausedTranscriber()
        let subject = VoiceComposerController(recorder: recorder, transcriber: transcriber, tickNanoseconds: 10_000_000_000)
        subject.startRecording()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()
        await eventually { transcriber.waiters.count == 1 }
        #expect(subject.phase == .transcribing)
        subject.cancel()
        subject.startRecording()
        await eventually { subject.isRecording }
        subject.stopAndTranscribe()
        await eventually { transcriber.waiters.count == 2 }
        let newURL = try #require(recorder.url)
        if outcome == "success" { transcriber.succeedFirst("Late old text") }
        else { transcriber.failFirst(outcome == "cancelled" ? CancellationError() : CocoaError(.fileReadUnknown)) }
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(subject.phase == .transcribing)
        #expect(FileManager.default.fileExists(atPath: newURL.path))
        subject.cancel()
        #expect(!FileManager.default.fileExists(atPath: newURL.path))
        transcriber.failFirst(CancellationError())
    }

    @Test func deniedMicrophonePermissionHasExplicitState() async {
        let recorder = FixtureRecorder(duration: 1, permission: false)
        let subject = VoiceComposerController(recorder: recorder, transcriber: FixtureTranscriber(text: "unused"))
        subject.startRecording()
        await eventually { subject.phase == .permissionDenied }
        #expect(recorder.startCount == 0)
    }

    private func eventually(_ predicate: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

struct ComposerDraftStoreTests {
    @Test func loadedConcurrentEditsPreserveTheCompetingDraftAndReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let a = ComposerDraftStore(url: url), b = ComposerDraftStore(url: url)
        let original = ComposerDraft(text: "Shared original", replyToMessageID: UUID())
        let first = ComposerDraft(text: "First edit", replyToMessageID: UUID())
        let second = ComposerDraft(text: "Second edit", replyToMessageID: UUID())
        try await a.save(original, for: id, accountID: "local")
        async let writeA = a.saveComparing(first, expected: original, cachedDrafts: [], for: id, accountID: "local")
        async let writeB = b.saveComparing(second, expected: original, cachedDrafts: [], for: id, accountID: "local")
        _ = try await (writeA, writeB)
        let current = try await a.snapshot(for: id, accountID: "local")
        let backups = try await a.preservedDrafts(for: id, accountID: "local").map(\.draft)
        #expect(backups.count == 1)
        let backup = try #require(backups.first)
        #expect((current == first && backup == second) || (current == second && backup == first))
    }

    @Test func unchangedStaleSnapshotNeverOverwritesAnotherWriter() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        let original = ComposerDraft(text: "Initial"), newer = ComposerDraft(text: "Other instance")
        try await store.save(original, for: id, accountID: "local")
        _ = try await store.saveComparing(newer, expected: original, cachedDrafts: [], for: id, accountID: "local")
        #expect(try await !store.saveComparing(original, expected: original, cachedDrafts: [], for: id, accountID: "local"))
        #expect(try await store.snapshot(for: id, accountID: "local") == newer)
        #expect(try await store.preservedDrafts(for: id, accountID: "local").isEmpty)
        let next = ComposerDraft(text: "Other instance continued")
        _ = try await store.saveComparing(next, expected: newer, cachedDrafts: [], for: id, accountID: "local")
        #expect(try await store.preservedDrafts(for: id, accountID: "local").isEmpty)
    }

    @Test(arguments: [false, true])
    func deadSendRecoveryKeepsACopyEvenWhenLaterEditsArrive(newDraftBeforeRecovery: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "Original unsent text", replyToMessageID: UUID()),
            processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.save(pending.draft, for: id, accountID: "local")
        try await store.beginSend(pending)
        if newDraftBeforeRecovery { try await store.save("New draft", for: id, accountID: "local") }
        let outcome = try await store.resolveSendPreservingDraft(pending, messageIsDurable: false)
        #expect(outcome == (newDraftBeforeRecovery ? .conflict : .restored))
        #expect(try await store.pendingSends(accountID: "local").isEmpty)
        #expect(try await store.preservedDrafts(for: id, accountID: "local").map(\.draft) == [pending.draft])
        if !newDraftBeforeRecovery {
            try await store.save("New draft", for: id, accountID: "local")
        }
        #expect(try await store.draft(for: id, accountID: "local") == "New draft")
        #expect(try await store.preservedDrafts(for: id, accountID: "local").map(\.draft) == [pending.draft])
        #expect(try await store.resolveSendPreservingDraft(pending, messageIsDurable: false) == .changed)
    }
    @Test func unloadedDraftPreservationKeepsDiskAndUnsavedCachedVersionsSeparate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID(), reply = UUID()
        let onDisk = ComposerDraft(text: "Saved version", replyToMessageID: reply)
        let cached = ComposerDraft(text: "Unsaved cached version")
        let new = ComposerDraft(text: "New input")
        try await store.save(onDisk, for: id, accountID: "a")
        try await store.save(ComposerDraft(text: "Account B"), for: id, accountID: "b")
        try await store.savePreservingExisting(new, cachedDrafts: [cached, onDisk], for: id, accountID: "a")
        let status = try await store.legacyDraftStatus(for: id, accountID: "a")
        #expect(status.preservedDrafts.map(\.draft) == [onDisk, cached])
        #expect(try await store.snapshot(for: id, accountID: "a") == new)
        #expect(try await store.draft(for: id, accountID: "b") == "Account B")
        try await store.save("Further edit", for: id, accountID: "a")
        #expect(try await store.legacyDraftStatus(for: id, accountID: "a").preservedDrafts == status.preservedDrafts)
        let unsaved = ComposerDraft(text: "Newest unsaved input", replyToMessageID: UUID())
        #expect(try await store.restorePreservedDraft(status.preservedDrafts[0], preserving: [unsaved], for: id, accountID: "a") == onDisk)
        #expect(try await store.snapshot(for: id, accountID: "a") == onDisk)
        let stale = PreservedComposerDraft(id: UUID(), draft: onDisk)
        #expect(try await store.discardPreservedDraft(stale, for: id, accountID: "a") == false)
        #expect(try await store.discardPreservedDraft(status.preservedDrafts[0], for: id, accountID: "a"))
        #expect(try await store.legacyDraftStatus(for: id, accountID: "a").preservedDrafts.map(\.draft)
            == [cached, ComposerDraft(text: "Further edit"), unsaved])
    }

    @Test func unloadedPreservationRefusesCorruptStorageWithoutOverwritingIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), scoped = ComposerDraftStore.scopedURL(for: url), id = UUID()
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: scoped)
        let store = ComposerDraftStore(url: url)
        await #expect(throws: (any Error).self) {
            try await store.savePreservingExisting(ComposerDraft(text: "new"), cachedDrafts: [ComposerDraft(text: "old")],
                for: id, accountID: "local")
        }
        #expect(try Data(contentsOf: scoped) == corrupt)
    }

    @Test func concurrentUnloadedEditsPreserveAllVersionsAcrossInstances() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let a = ComposerDraftStore(url: url), b = ComposerDraftStore(url: url)
        try await a.save("Initial", for: id, accountID: "local")
        async let first: Void = a.savePreservingExisting(ComposerDraft(text: "First edit"), cachedDrafts: [], for: id, accountID: "local")
        async let second: Void = b.savePreservingExisting(ComposerDraft(text: "Second edit"), cachedDrafts: [], for: id, accountID: "local")
        _ = try await (first, second)
        let visible = try await a.snapshot(for: id, accountID: "local")
        let saved = try await b.preservedDrafts(for: id, accountID: "local")
        #expect(Set(([visible] + saved.map(\.draft)).map(\.text)) == Set(["Initial", "First edit", "Second edit"]))
        #expect(saved.count == 2)
    }

    @Test func committingASendCannotRemoveAnEarlierPreservedDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url)
        try await store.save("Earlier draft", for: id, accountID: "local")
        try await store.savePreservingExisting(ComposerDraft(text: "Send this"), cachedDrafts: [], for: id, accountID: "local")
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "Send this"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.beginSend(pending)
        #expect(try await store.resolveSend(pending, messageIsDurable: true) == .committed)
        let reopened = ComposerDraftStore(url: url)
        #expect(try await reopened.snapshot(for: id, accountID: "local") == ComposerDraft())
        #expect(try await reopened.preservedDrafts(for: id, accountID: "local").map(\.draft.text) == ["Earlier draft"])
    }

    @Test func scopedDraftsAndPendingSendsNeverCrossAccounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        let a = ComposerDraft(text: "account A", replyToMessageID: UUID())
        let b = ComposerDraft(text: "account B", replyToMessageID: UUID())
        try await store.save(a, for: id, accountID: "account-a")
        try await store.save(b, for: id, accountID: "account-b")
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "account-a",
            draft: a, processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.beginSend(pending)
        #expect(try await store.snapshot(for: id, accountID: "account-a") == ComposerDraft())
        #expect(try await store.snapshot(for: id, accountID: "account-b") == b)
        #expect(try await store.pendingSends(accountID: "account-b").isEmpty)
        #expect(try await store.resolveSend(pending, messageIsDurable: false) == .restored)
        #expect(try await store.snapshot(for: id, accountID: "account-a") == a)
        #expect(try await store.snapshot(for: id, accountID: "account-b") == b)
    }

    @Test func unassignedLegacyDraftIsStagedSeparatelyAndSurvivesNewEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let old = ComposerDraft(text: "old draft", replyToMessageID: UUID())
        try await first.save(old, for: id)
        #expect(try await second.snapshot(for: id, accountID: "account-a") == ComposerDraft())
        try await second.save("new draft", for: id, accountID: "account-a")
        #expect(try await first.stageLegacyDraft(for: id, accountID: "account-a"))
        #expect(try await first.draft(for: id, accountID: "account-a") == "new draft")
        let staged = try #require(try await first.stagedLegacyDraft(for: id, accountID: "account-a"))
        #expect(staged.draft == old)
        #expect(try await first.stagedLegacyDraft(for: id, accountID: "account-b") == nil)
        #expect(try await first.snapshot(for: id) == old)
        #expect(try await second.stageLegacyDraft(for: id, accountID: "account-b") == false)
        try await second.save("edited again", for: id, accountID: "account-a")
        #expect(try await first.stagedLegacyDraft(for: id, accountID: "account-a") == staged)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "account-a",
            draft: ComposerDraft(text: "edited again"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await first.beginSend(pending)
        #expect(try await first.resolveSend(pending, messageIsDurable: false) == .restored)
        #expect(try await first.stagedLegacyDraft(for: id, accountID: "account-a") == staged)
        #expect(try await first.restoreStagedLegacyDraft(for: id, accountID: "account-a") == old)
        #expect(try await first.preservedDrafts(for: id, accountID: "account-a").map(\.draft) == [ComposerDraft(text: "edited again")])
        try await second.remove(for: id, accountID: "account-a")
        #expect(try await first.restoreStagedLegacyDraft(for: id, accountID: "account-a") == old)
        try await second.save("edited again", for: id, accountID: "account-a")
        #expect(try await first.stagedLegacyDraft(for: id, accountID: "account-a") == staged)
        #expect(try await first.discardStagedLegacyDraft(StagedLegacyComposerDraft(id: UUID(), draft: old), for: id, accountID: "account-a") == false)
        #expect(try await second.discardStagedLegacyDraft(staged, for: id, accountID: "account-a"))
        #expect(try await first.draft(for: id, accountID: "account-a") == "edited again")
        #expect(try await first.stagedLegacyDraft(for: id, accountID: "account-a") == nil)
        let scopedBytes = try String(contentsOf: ComposerDraftStore.scopedURL(for: url), encoding: .utf8)
        #expect(!scopedBytes.contains("old draft"))
    }

    @Test func twoAccountsCannotBothClaimTheSameUnassignedLegacyDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let original = ComposerDraft(text: "unassigned legacy draft")
        try await first.save(original, for: id)
        async let a = first.stageLegacyDraft(for: id, accountID: "account-a")
        async let b = second.stageLegacyDraft(for: id, accountID: "account-b")
        let results = try await [a, b]
        #expect(results.filter { $0 }.count == 1)
        let stagedA = try await first.stagedLegacyDraft(for: id, accountID: "account-a")
        let stagedB = try await second.stagedLegacyDraft(for: id, accountID: "account-b")
        #expect([stagedA, stagedB].compactMap { $0?.draft } == [original])
        #expect(try await first.snapshot(for: id) == original)
    }

    @Test func staleDismissalCannotEraseANewerIdenticalLegacyDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        let original = ComposerDraft(text: "same text")
        try await store.save(original, for: id)
        #expect(try await store.stageLegacyDraft(for: id, accountID: "local"))
        let first = try #require(try await store.stagedLegacyDraft(for: id, accountID: "local"))
        #expect(try await store.discardStagedLegacyDraft(first, for: id, accountID: "local"))
        try await store.save(ComposerDraft(text: "intermediate"), for: id)
        #expect(try await store.stageLegacyDraft(for: id, accountID: "local"))
        let intermediate = try #require(try await store.stagedLegacyDraft(for: id, accountID: "local"))
        #expect(try await store.discardStagedLegacyDraft(intermediate, for: id, accountID: "local"))
        try await store.save(original, for: id)
        #expect(try await store.stageLegacyDraft(for: id, accountID: "local"))
        let second = try #require(try await store.stagedLegacyDraft(for: id, accountID: "local"))
        #expect(second.id != first.id)
        #expect(try await store.discardStagedLegacyDraft(first, for: id, accountID: "local") == false)
        #expect(try await store.stagedLegacyDraft(for: id, accountID: "local") == second)
    }

    @Test func olderWriterCannotEraseScopedDraftsOrJournalAndItsNewTextIsStillDiscoverable() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url)
        try await store.save("Old app draft", for: id)
        try await store.save("New app draft", for: id, accountID: "local")
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "New app draft"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.beginSend(pending)
        #expect(try await store.stageLegacyDraft(for: id, accountID: "local"))
        let staged = try #require(try await store.stagedLegacyDraft(for: id, accountID: "local"))
        // Simulate an older process replacing its cached file without taking
        // the current lock; it has no access to the separate v2 file.
        try JSONEncoder().encode([id.uuidString: "Old app edited again"]).write(to: url, options: .atomic)
        #expect(try await store.pendingSends(accountID: "local") == [pending])
        #expect(try await store.stagedLegacyDraft(for: id, accountID: "local") == staged)
        #expect(try await store.legacyDraftStatus(for: id, accountID: "local").hasUnassignedDraft)
        #expect(try await store.resolveSend(pending, messageIsDurable: false) == .restored)
        #expect(try await store.draft(for: id, accountID: "local") == "New app draft")
        #expect(try await store.discardStagedLegacyDraft(staged, for: id, accountID: "local"))
        #expect(try await store.stageLegacyDraft(for: id, accountID: "local"))
        #expect(try await store.stagedLegacyDraft(for: id, accountID: "local")?.draft.text == "Old app edited again")
    }

    @Test func earlierScopedBackupAndClaimMigrateWithoutLosingTheDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url), old = ComposerDraft(text: "Earlier staged draft", replyToMessageID: UUID())
        try await store.save(old, for: id)
        let oldObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old))
        let account = Data("local".utf8).base64EncodedString()
        let raw = try JSONSerialization.data(withJSONObject: [
            "account:\(account):\(id.uuidString)": ["text": "", "legacyBackup": oldObject],
            "legacy-claim:\(id.uuidString)": ["text": "", "legacyClaim": oldObject],
        ])
        try raw.write(to: ComposerDraftStore.scopedURL(for: url))
        let first = try #require(try await store.stagedLegacyDraft(for: id, accountID: "local"))
        #expect(first.draft == old)
        #expect(try await store.stagedLegacyDraft(for: id, accountID: "local") == first)
        #expect(try await store.legacyDraftStatus(for: id, accountID: "local").hasUnassignedDraft == false)
        #expect(try await store.discardStagedLegacyDraft(first, for: id, accountID: "local"))
        let rewritten = try String(contentsOf: ComposerDraftStore.scopedURL(for: url), encoding: .utf8)
        #expect(!rewritten.contains("Earlier staged draft"))
        #expect(try await store.snapshot(for: id) == old)
    }

    @Test func unsafeScopedDraftFileCannotOverwriteItsTargetOrLegacyDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), target = directory.appending(path: "unrelated")
        let original = Data("unrelated content".utf8), id = UUID()
        try original.write(to: target)
        let store = ComposerDraftStore(url: url)
        try await store.save("old draft", for: id)
        let legacy = try Data(contentsOf: url)
        try FileManager.default.createSymbolicLink(at: ComposerDraftStore.scopedURL(for: url), withDestinationURL: target)
        await #expect(throws: (any Error).self) { try await store.save("must not write", for: id, accountID: "local") }
        #expect(try Data(contentsOf: target) == original)
        #expect(try Data(contentsOf: url) == legacy)
    }

    @Test func recoveryWaitsForLiveSendersAndOnlyRestoresAfterCanonicalRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json"))
        let make: (String) -> PendingComposerSend = { text in
            PendingComposerSend(conversationID: UUID(), messageID: UUID(), accountID: "local",
                draft: ComposerDraft(text: text), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        }
        let live = make("live"), missing = make("missing"), committed = make("committed"), unsent = make("unsent")
        for pending in [live, missing, committed, unsent] {
            try await store.save(pending.draft, for: pending.conversationID, accountID: "local")
            try await store.beginSend(pending)
        }
        let report = try await store.recoverSends(accountID: "local", senderIsActive: { $0 == live },
            canonicalMessageExists: { pending in
                if pending == live { Issue.record("A live sender must not be read"); return false }
                if pending == missing { return nil }
                return pending == committed
            })
        #expect(report.waiting == [live])
        #expect(report.unavailable == [missing])
        #expect(report.committed == [committed])
        #expect(report.restored == [unsent])
        #expect(try await store.draft(for: unsent.conversationID, accountID: "local") == "unsent")
        #expect(Set(try await store.pendingSends(accountID: "local").map(\.messageID)) == Set([live.messageID, missing.messageID]))
    }

    @Test func recoveryKeepsTheOriginalWhenNewDraftAppearsDuringCanonicalRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url), other = ComposerDraftStore(url: url)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "original"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.save(pending.draft, for: id, accountID: "local")
        try await store.beginSend(pending)
        let report = try await store.recoverSends(accountID: "local", senderIsActive: { _ in false },
            canonicalMessageExists: { _ in
                try await other.save("new", for: id, accountID: "local")
                return false
            })
        #expect(report.conflicts == [pending])
        #expect(try await store.draft(for: id, accountID: "local") == "new")
        #expect(try await store.pendingSends(accountID: "local") == [pending])
    }

    @Test func failedCanonicalReadLeavesJournalUntouched() async throws {
        struct FixtureError: Error {}
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "original"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await store.save(pending.draft, for: id, accountID: "local")
        try await store.beginSend(pending)
        let bytes = try Data(contentsOf: ComposerDraftStore.scopedURL(for: url))
        await #expect(throws: FixtureError.self) {
            _ = try await store.recoverSends(accountID: "local", senderIsActive: { _ in false },
                canonicalMessageExists: { _ in throw FixtureError() })
        }
        #expect(try Data(contentsOf: ComposerDraftStore.scopedURL(for: url)) == bytes)
        #expect(try await store.pendingSends(accountID: "local") == [pending])
    }

    @Test func sendJournalSurvivesReopenAndPreservesNewDraftOnConflict() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID(), reply = UUID()
        let first = ComposerDraftStore(url: url), reopened = ComposerDraftStore(url: url)
        let original = ComposerDraft(text: "original message", replyToMessageID: reply)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "account-a",
            draft: original, processID: 123, processStartSeconds: 42, processStartMicroseconds: 4)
        try await first.save(original, for: id, accountID: "account-a")
        try await first.beginSend(pending)
        #expect(try await reopened.snapshot(for: id, accountID: "account-a") == ComposerDraft())
        #expect(try await reopened.pendingSends(accountID: "account-a") == [pending])
        #expect(try await reopened.pendingSends(accountID: "account-b").isEmpty)
        try await reopened.save("new draft", for: id, accountID: "account-a")
        #expect(try await first.resolveSend(pending, messageIsDurable: false) == .conflict)
        #expect(try await first.draft(for: id, accountID: "account-a") == "new draft")
        #expect(try await first.pendingSends(accountID: "account-a") == [pending])
        try await reopened.remove(for: id, accountID: "account-a")
        #expect(try await first.resolveSend(pending, messageIsDurable: false) == .restored)
        #expect(try await reopened.snapshot(for: id, accountID: "account-a") == original)
        #expect(try await reopened.pendingSends(accountID: "account-a").isEmpty)
        #expect(try await first.resolveSend(pending, messageIsDurable: false) == .changed)
    }

    @Test func sendJournalCommitLeavesAnotherInstancesNewDraftIntact() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID(), other = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "sent"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await first.save(pending.draft, for: id, accountID: "local")
        try await first.save("other conversation", for: other, accountID: "local")
        try await first.beginSend(pending)
        try await second.save("next draft", for: id, accountID: "local")
        #expect(try await second.resolveSend(pending, messageIsDurable: true) == .committed)
        #expect(try await first.draft(for: id, accountID: "local") == "next draft")
        #expect(try await first.draft(for: other, accountID: "local") == "other conversation")
        #expect(try await first.pendingSends(accountID: "local").isEmpty)
    }

    @Test func multiplePendingSendsDoNotEraseOneAnother() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let one = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "one",
            draft: ComposerDraft(text: "first"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        let two = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "one",
            draft: ComposerDraft(text: "second"), processID: 124, processStartSeconds: nil, processStartMicroseconds: nil)
        try await first.save(one.draft, for: id, accountID: "one")
        try await first.beginSend(one)
        try await second.save(two.draft, for: id, accountID: "one")
        try await second.beginSend(two)
        #expect(try await first.resolveSend(one, messageIsDurable: false) == .restored)
        #expect(try await second.resolveSend(two, messageIsDurable: false) == .conflict)
        #expect(try await first.draft(for: id, accountID: "one") == "first")
        #expect(try await first.pendingSends(accountID: "one") == [two])
        #expect(try await first.resolveSend(two, messageIsDurable: true) == .committed)
        #expect(try await second.draft(for: id, accountID: "one") == "first")
    }

    @Test func staleSendCannotConsumeAnotherInstancesEditOrReplaceJournal() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let pending = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "old"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        try await first.save(pending.draft, for: id, accountID: "local")
        try await second.save("new", for: id, accountID: "local")
        await #expect(throws: ComposerSendJournalError.draftChanged) { try await first.beginSend(pending) }
        #expect(try await first.draft(for: id, accountID: "local") == "new")
        #expect(try await first.pendingSends(accountID: "local").isEmpty)
        try await second.save(pending.draft, for: id, accountID: "local")
        try await first.beginSend(pending)
        try await second.save(pending.draft, for: id, accountID: "local")
        await #expect(throws: ComposerSendJournalError.duplicateMessage) { try await second.beginSend(pending) }
        #expect(try await first.pendingSends(accountID: "local") == [pending])
    }

    @Test func malformedJournalIsNeverTreatedAsAnEmptyOrWritableDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), id = UUID(), differentID = UUID()
        let invalid = PendingComposerSend(conversationID: differentID, messageID: UUID(), accountID: "local",
            draft: ComposerDraft(text: "keep me"), processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        let encoder = JSONEncoder()
        let rawPending = try JSONSerialization.jsonObject(with: encoder.encode(invalid))
        let raw = try JSONSerialization.data(withJSONObject: [id.uuidString: ["text": "", "pendingSends": [rawPending]]])
        let scoped = ComposerDraftStore.scopedURL(for: url)
        try raw.write(to: scoped)
        let store = ComposerDraftStore(url: url)
        await #expect(throws: ComposerSendJournalError.invalidRecord) { _ = try await store.pendingSends(accountID: "local") }
        await #expect(throws: ComposerSendJournalError.invalidRecord) { try await store.save("must not replace", for: id, accountID: "local") }
        #expect(try Data(contentsOf: scoped) == raw)
    }

    @Test func journalRejectsInvalidProcessIdentityBeforeChangingDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let store = ComposerDraftStore(url: url)
        let draft = ComposerDraft(text: "keep me")
        try await store.save(draft, for: id, accountID: "local")
        let original = try Data(contentsOf: ComposerDraftStore.scopedURL(for: url))
        let invalid = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local", draft: draft,
            processID: 123, processStartSeconds: 42, processStartMicroseconds: nil)
        await #expect(throws: ComposerSendJournalError.invalidRecord) { try await store.beginSend(invalid) }
        #expect(try Data(contentsOf: ComposerDraftStore.scopedURL(for: url)) == original)
        #expect(try await store.snapshot(for: id, accountID: "local") == draft)
    }

    @Test func concurrentInstancesCannotBothClaimTheSameDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let draft = ComposerDraft(text: "one message")
        try await first.save(draft, for: id, accountID: "local")
        let one = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local", draft: draft,
            processID: 123, processStartSeconds: nil, processStartMicroseconds: nil)
        let two = PendingComposerSend(conversationID: id, messageID: UUID(), accountID: "local", draft: draft,
            processID: 124, processStartSeconds: nil, processStartMicroseconds: nil)
        let results = await withTaskGroup(of: String.self, returning: [String].self) { group in
            group.addTask {
                do { try await first.beginSend(one); return "claimed" }
                catch ComposerSendJournalError.draftChanged { return "changed" }
                catch { return "unexpected" }
            }
            group.addTask {
                do { try await second.beginSend(two); return "claimed" }
                catch ComposerSendJournalError.draftChanged { return "changed" }
                catch { return "unexpected" }
            }
            var values: [String] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(Set(results) == Set(["claimed", "changed"]))
        let pending = try await first.pendingSends(accountID: "local")
        #expect(pending.count == 1)
        #expect(pending.first == one || pending.first == two)
        #expect(try await second.snapshot(for: id, accountID: "local") == ComposerDraft())
    }

    @Test func legacyTextDraftsMigrateWithoutLosingOtherConversationsOrReplyTargets() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), first = UUID(), second = UUID(), reply = UUID()
        try JSONEncoder().encode([first.uuidString: "first", second.uuidString: "second"]).write(to: url)
        let store = ComposerDraftStore(url: url)
        #expect(try await store.snapshot(for: first) == ComposerDraft(text: "first"))
        try await store.save(ComposerDraft(text: "updated", replyToMessageID: reply), for: first)
        try await ComposerDraftStore(url: url).save("second updated", for: second)
        let reopened = ComposerDraftStore(url: url)
        #expect(try await reopened.snapshot(for: first) == ComposerDraft(text: "updated", replyToMessageID: reply))
        #expect(try await reopened.draft(for: second) == "second updated")
        try await reopened.save("edited", for: first)
        #expect(try await reopened.snapshot(for: first) == ComposerDraft(text: "edited", replyToMessageID: reply))
        try await reopened.remove(for: first)
        #expect(try await reopened.snapshot(for: first) == ComposerDraft())
    }

    @Test func draftsAreIsolatedAndSurviveReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json")
        let firstID = UUID(), secondID = UUID()
        let store = ComposerDraftStore(url: url)
        try await store.save("first draft", for: firstID)
        try await store.save("second draft", for: secondID)

        let reopened = ComposerDraftStore(url: url)
        #expect(try await reopened.draft(for: firstID) == "first draft")
        #expect(try await reopened.draft(for: secondID) == "second draft")
        try await reopened.remove(for: firstID)
        #expect(try await reopened.draft(for: firstID).isEmpty)
        #expect(try await reopened.draft(for: secondID) == "second draft")
    }

    @Test func independentlyOpenedStoresDoNotOverwriteOtherConversations() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "drafts.json"), firstID = UUID(), secondID = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        #expect(try await first.draft(for: firstID).isEmpty)
        #expect(try await second.draft(for: secondID).isEmpty)
        try await first.save("first", for: firstID)
        try await second.save("second", for: secondID)
        #expect(try await first.draft(for: secondID) == "second")
        let reopened = ComposerDraftStore(url: url)
        #expect(try await reopened.draft(for: firstID) == "first")
        #expect(try await reopened.draft(for: secondID) == "second")
    }

    @Test func unreadableDraftDataIsNeverOverwrittenAfterAFailedRead() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), original = Data("{invalid draft data".utf8), id = UUID()
        try original.write(to: url)
        let store = ComposerDraftStore(url: url)
        await #expect(throws: (any Error).self) { _ = try await store.draft(for: id) }
        await #expect(throws: (any Error).self) { try await store.save("must not overwrite", for: id) }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func failedSaveDoesNotBecomeAnInMemoryDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a directory".utf8).write(to: directory)
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        await #expect(throws: (any Error).self) { try await store.save("not saved", for: id) }
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(try await store.draft(for: id).isEmpty)
    }

    @Test func anotherProcessHoldingTheDraftLockBlocksWritesUntilRelease() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appending(path: "ready"), input = Pipe(), child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", directory.appending(path: ".composer-drafts.lock").path, marker.path]
        child.standardInput = input
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        let done = DispatchSemaphore(value: 0)
        let write = Task.detached {
            defer { done.signal() }
            try await store.save("protected", for: id)
        }
        let completedEarly = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: done.wait(timeout: .now() + 0.25) == .success) }
        }
        #expect(!completedEarly)
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        try await write.value
        #expect(try await store.draft(for: id) == "protected")
    }

    @Test(arguments: ["symlink", "hardlink", "directory", "fifo"])
    func unsafeDraftLocksAreRejectedAndDoNotOverwriteTheTarget(mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = directory.appending(path: ".composer-drafts.lock"), target = directory.appending(path: "other")
        let original = Data("unrelated contents".utf8)
        try original.write(to: target)
        switch mode {
        case "symlink": try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        case "hardlink": #expect(Darwin.link(target.path, lock.path) == 0)
        case "directory": try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        default: #expect(mkfifo(lock.path, S_IRUSR | S_IWUSR) == 0)
        }
        let store = ComposerDraftStore(url: directory.appending(path: "drafts.json")), id = UUID()
        await #expect(throws: (any Error).self) { try await store.save("must not write", for: id) }
        #expect(try Data(contentsOf: target) == original)
        try FileManager.default.removeItem(at: lock)
        try await store.save("recovered", for: id)
        #expect(try await store.draft(for: id) == "recovered")
    }

    @Test(arguments: ["symlink", "hardlink", "directory", "fifo"])
    func unsafeDraftFilesAreRejectedWithoutReplacingTheirTarget(mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "drafts.json"), target = directory.appending(path: "other")
        let original = Data("unrelated contents".utf8)
        try original.write(to: target)
        switch mode {
        case "symlink": try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        case "hardlink": #expect(Darwin.link(target.path, url.path) == 0)
        case "directory": try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        default: #expect(mkfifo(url.path, S_IRUSR | S_IWUSR) == 0)
        }
        let store = ComposerDraftStore(url: url), id = UUID()
        await #expect(throws: (any Error).self) { _ = try await store.draft(for: id) }
        await #expect(throws: (any Error).self) { try await store.save("must not write", for: id) }
        #expect(try Data(contentsOf: target) == original)
        try FileManager.default.removeItem(at: url)
        try await store.save("recovered", for: id)
        #expect(try await store.draft(for: id) == "recovered")
    }
}

@MainActor
struct SystemSpeechTranscriberTests {
    @Test(arguments: ["success", "failure"])
    func lateRecognizerCallbacksAndCancellationCannotAffectNewSession(outcome: String) async throws {
        let driver = SpeechRecognitionFixture()
        let transcriber = SystemSpeechTranscriber(permission: { true }, startRecognition: { url, completion in
            driver.start(url: url, completion: completion)
        })
        defer { transcriber.cancel() }
        let first = Task { try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/old.m4a")) }
        for _ in 0..<500 where driver.completions.count < 1 { try await Task.sleep(for: .milliseconds(2)) }
        let oldID = try #require(transcriber.activeRecognitionID)
        transcriber.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        let second = Task { try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/new.m4a")) }
        for _ in 0..<500 where driver.completions.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        let newID = try #require(transcriber.activeRecognitionID)
        #expect(oldID != newID)
        if outcome == "success" { driver.completions[0](.success("Old result")) }
        else { driver.completions[0](.failure(CocoaError(.fileReadUnknown))) }
        transcriber.cancelIfCurrent(id: oldID)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(transcriber.activeRecognitionID == newID)
        #expect(driver.cancelled == [0])
        driver.completions[1](.success("New result"))
        #expect(try await second.value == "New result")
        #expect(transcriber.activeRecognitionID == nil)
    }

    @Test func synchronousStartFailureDoesNotLeaveAnActiveSession() async throws {
        let transcriber = SystemSpeechTranscriber(permission: { true }, startRecognition: { _, _ in
            throw VoiceComposerError.recognizerUnavailable
        })
        await #expect(throws: VoiceComposerError.recognizerUnavailable) {
            _ = try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/test.m4a"))
        }
        #expect(transcriber.activeRecognitionID == nil)
    }

    @Test func cancellingTheCurrentTaskStopsItsRecognitionOnce() async throws {
        let driver = SpeechRecognitionFixture()
        let transcriber = SystemSpeechTranscriber(permission: { true }, startRecognition: { url, completion in
            driver.start(url: url, completion: completion)
        })
        let task = Task { try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/test.m4a")) }
        for _ in 0..<500 where driver.completions.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        try #require(transcriber.activeRecognitionID != nil)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(transcriber.activeRecognitionID == nil)
        #expect(driver.cancelled == [0])
        driver.completions[0](.success("Late result"))
        for _ in 0..<10 { await Task.yield() }
        #expect(transcriber.activeRecognitionID == nil)
        #expect(driver.cancelled == [0])
    }

    @Test func alreadyCancelledRequestCannotCancelTheActiveRecognizer() async throws {
        let driver = SpeechRecognitionFixture()
        let transcriber = SystemSpeechTranscriber(permission: { true }, startRecognition: { url, completion in
            driver.start(url: url, completion: completion)
        })
        defer { transcriber.cancel() }
        let active = Task { try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/active.m4a")) }
        for _ in 0..<500 where driver.completions.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        let activeID = try #require(transcriber.activeRecognitionID)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await transcriber.transcribe(fileURL: URL(fileURLWithPath: "/cancelled.m4a"))
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(transcriber.activeRecognitionID == activeID)
        #expect(driver.cancelled.isEmpty)
        driver.completions[0](.success("Active result"))
        #expect(try await active.value == "Active result")
    }
}

@MainActor
private final class SpeechRecognitionFixture {
    private(set) var completions: [SystemSpeechTranscriber.RecognitionCompletion] = []
    private(set) var cancelled: [Int] = []
    func start(url: URL, completion: @escaping SystemSpeechTranscriber.RecognitionCompletion) -> @MainActor () -> Void {
        let index = completions.count
        completions.append(completion)
        return { self.cancelled.append(index) }
    }
}

@MainActor
private final class FixtureRecorder: VoiceRecordingDriver {
    var duration: TimeInterval
    let permission: Bool
    var startCount = 0
    var stopCount = 0
    var cancelCount = 0
    private(set) var url: URL?

    init(duration: TimeInterval, permission: Bool = true) {
        self.duration = duration
        self.permission = permission
    }

    func requestPermission() async -> Bool { permission }
    func start(maximumDuration: TimeInterval) throws {
        startCount += 1
        let url = FileManager.default.temporaryDirectory.appending(path: "fixture-\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: url.path, contents: Data("audio".utf8))
        self.url = url
    }
    func currentDuration() -> TimeInterval { duration }
    func currentLevel() -> Float { 0.25 }
    func stop() throws -> VoiceRecording {
        stopCount += 1
        return VoiceRecording(fileURL: url!, duration: duration)
    }
    func cancel() {
        cancelCount += 1
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
    }
}

@MainActor
private final class FixtureTranscriber: VoiceTranscribing {
    let text: String
    let waitsForCancellation: Bool
    var calls = 0
    var cancelled = false
    init(text: String, waitsForCancellation: Bool = false) {
        self.text = text
        self.waitsForCancellation = waitsForCancellation
    }
    func requestPermission() async -> Bool { true }
    func transcribe(fileURL: URL) async throws -> String {
        calls += 1
        while waitsForCancellation && !cancelled {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        if cancelled { throw CancellationError() }
        return text
    }
    func cancel() { cancelled = true }
}

@MainActor
private final class PausedTranscriber: VoiceTranscribing {
    private(set) var waiters: [CheckedContinuation<String, Error>] = []
    func requestPermission() async -> Bool { true }
    func transcribe(fileURL: URL) async throws -> String {
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }
    func cancel() {}
    func failFirst(_ error: Error) { waiters.removeFirst().resume(throwing: error) }
    func succeedFirst(_ value: String) { waiters.removeFirst().resume(returning: value) }
}
