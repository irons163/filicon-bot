import Foundation
import XCTest
@testable import FiliconMCP

private final class MCPFenceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func read() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

final class MCPReplyFenceTests: XCTestCase {
    private func wait(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: semaphore.wait(timeout: .now() + 5) == .success) }
        }
    }

    func testCombinedAuthoritiesDeduplicateAndEnforceEveryFence() throws {
        let first = MCPReplyFence(), second = MCPReplyFence(), third = MCPReplyFence()
        let left = MCPReplyAuthority().adding(first).adding(second)
        let right = MCPReplyAuthority().adding(third).adding(second)
        let combined = left.combining(right)
        XCTAssertEqual(try combined.commit { 42 }, 42)
        third.invalidate()
        XCTAssertThrowsError(try combined.commit {}) { XCTAssertEqual($0 as? MCPError, .cancelled) }
        XCTAssertNoThrow(try left.commit {})
        second.invalidate()
        XCTAssertThrowsError(try left.commit {}) { XCTAssertEqual($0 as? MCPError, .cancelled) }
    }

    func testRevocationWaitsForAnAlreadyStartedCommitAndBlocksLaterCommits() async throws {
        let fence = MCPReplyFence(), authority = MCPReplyAuthority().adding(fence)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), attempted = DispatchSemaphore(value: 0)
        let revoked = MCPFenceFlag()
        let commit = Task.detached {
            try authority.commit {
                entered.signal()
                guard release.wait(timeout: .now() + 5) == .success else { throw MCPError.timeout }
                return 42
            }
        }
        defer { release.signal(); commit.cancel() }
        let didEnter = await wait(entered)
        XCTAssertTrue(didEnter)
        let revocation = Task.detached { attempted.signal(); fence.invalidate(); revoked.set() }
        let didAttempt = await wait(attempted)
        XCTAssertTrue(didAttempt)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(revoked.read(), "Revocation cannot overtake an already-started commit")
        release.signal()
        let result = try await commit.value
        await revocation.value
        XCTAssertEqual(result, 42)
        XCTAssertTrue(revoked.read())
        XCTAssertThrowsError(try authority.commit {}) { XCTAssertEqual($0 as? MCPError, .cancelled) }
    }
}
