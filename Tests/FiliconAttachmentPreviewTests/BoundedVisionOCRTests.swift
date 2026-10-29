import Foundation
import Testing

private final class VisionTestStart: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.withLock { value = true } }
    var started: Bool { lock.withLock { value } }
}

@Suite("Bounded Vision test runner")
struct BoundedVisionOCRTests {
    @Test func returnsRecognitionAndPropagatesFailures() async throws {
        enum FixtureError: Error { case failed }
        let runner = BoundedVisionOCR()
        let result = try await runner.run(timeout: .seconds(1)) { "recognized" }
        #expect(result == "recognized")
        await #expect(throws: FixtureError.self) {
            try await runner.run(timeout: .seconds(1)) { throw FixtureError.failed }
        }
    }

    @Test func stuckRecognitionTimesOutAndDoesNotStartAnother() async throws {
        let runner = BoundedVisionOCR()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let started = ContinuousClock.now
        await #expect(throws: BoundedVisionOCR.Failure.timedOut) {
            try await runner.run(timeout: .milliseconds(100)) { gate.wait(); return "late" }
        }
        #expect(started.duration(to: .now) < .seconds(3))
        await #expect(throws: BoundedVisionOCR.Failure.unavailable) {
            try await runner.run(timeout: .seconds(1)) { Issue.record("A timed-out runner must not start more work"); return "wrong" }
        }
    }

    @Test func cancellationReleasesTheWaitingTestAndRejectsMoreWork() async throws {
        let runner = BoundedVisionOCR(), gate = DispatchSemaphore(value: 0), entered = VisionTestStart()
        defer { gate.signal() }
        let task = Task { try await runner.run(timeout: .seconds(30)) { entered.mark(); gate.wait(); return "late" } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !entered.started, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(entered.started)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: BoundedVisionOCR.Failure.unavailable) {
            try await runner.run(timeout: .seconds(1)) { Issue.record("A cancelled runner must not start more work"); return "wrong" }
        }
    }
}
