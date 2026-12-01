import Foundation
import XCTest
@testable import FiliconMCP

private final class TaskCancellationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ value: String) { lock.lock(); entries.append(value); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return entries }
}

final class MCPTaskSnapshotTests: XCTestCase {
    private func task(_ status: String = "working") -> [String: MCPJSONValue] {
        ["taskId": .string("synthetic-secret"), "status": .string(status),
         "createdAt": .string("2026-11-18T00:00:00.000Z"), "lastUpdatedAt": .string("2026-11-18T00:00:01Z"),
         "ttlMs": .number(30_000), "pollIntervalMs": .number(1_500)]
    }

    func testCreationAndTerminalResults() throws {
        var creation = task()
        creation["resultType"] = .string("task")
        let first = try MCPTaskSnapshot(.object(creation), isCreation: true)
        XCTAssertEqual(first.pollMilliseconds, 1_500)
        guard case .working = first.state else { return XCTFail("Expected working") }
        var completed = task("completed")
        completed["resultType"] = .string("complete")
        completed["result"] = .object(["content": .array([])])
        let last = try MCPTaskSnapshot(.object(completed), expectedID: first.id)
        guard case .completed(let result) = last.state else { return XCTFail("Expected completed") }
        XCTAssertEqual(result.objectValue?["content"], .array([]))
        var input = task("input_required")
        input["inputRequests"] = .object(["prompt": .object(["method": .string("elicitation/create")])])
        guard case .inputRequired(let requests) = try MCPTaskSnapshot(.object(input)).state else { return XCTFail("Expected input") }
        XCTAssertEqual(requests.count, 1)
    }

    func testRejectsMalformedOrMismatchedTaskWithoutLeakingIdentifier() throws {
        var scenarios: [[String: MCPJSONValue]] = []
        var missing = task(); missing.removeValue(forKey: "taskId"); scenarios.append(missing)
        var large = task(); large["taskId"] = .string(String(repeating: "a", count: 4_097)); scenarios.append(large)
        var date = task(); date["createdAt"] = .string("not-a-date"); scenarios.append(date)
        var ttl = task(); ttl["ttlMs"] = .number(-1); scenarios.append(ttl)
        var fractional = task(); fractional["pollIntervalMs"] = .number(2.5); scenarios.append(fractional)
        var overflow = task(); overflow["pollIntervalMs"] = .number(1e30); scenarios.append(overflow)
        var unknown = task("unexpected"); scenarios.append(unknown)
        unknown = task("completed"); scenarios.append(unknown)
        unknown = task("input_required"); unknown["inputRequests"] = .object(Dictionary(uniqueKeysWithValues: (0..<17).map { (String($0), .object([:])) })); scenarios.append(unknown)
        for object in scenarios {
            XCTAssertThrowsError(try MCPTaskSnapshot(.object(object))) { error in
                XCTAssertFalse(String(describing: error).contains("synthetic-secret"))
            }
        }
        XCTAssertThrowsError(try MCPTaskSnapshot(.object(task()), expectedID: "different-secret")) { error in
            XCTAssertFalse(String(describing: error).contains("secret"))
        }
        var unicode = task(); unicode["taskId"] = .string("café")
        XCTAssertThrowsError(try MCPTaskSnapshot(.object(unicode), expectedID: "cafe\u{301}"))
    }

    func testPollingFloorAndTaskErrorDoesNotExposeHandle() throws {
        var working = task(); working["ttlMs"] = .null; working["pollIntervalMs"] = .number(0)
        XCTAssertEqual(try MCPTaskSnapshot(.object(working)).pollMilliseconds, 250)
        var failed = task("failed")
        failed["error"] = .object(["code": .number(-32000), "message": .string("failed synthetic-secret")])
        guard case .failed(let code, let message) = try MCPTaskSnapshot(.object(failed)).state else { return XCTFail("Expected failure") }
        XCTAssertEqual(code, -32000)
        XCTAssertFalse(message.contains("synthetic-secret"))
    }

    func testCancellationAroundTaskRegistrationIsSentAtMostOnce() async {
        let first = TaskCancellationLog(), before = MCPTaskCancellationState { first.append($0) }
        before.cancel()
        before.register("synthetic-one")
        before.cancel()
        await before.cancellationTask()?.value
        before.finish()
        XCTAssertEqual(first.snapshot(), ["synthetic-one"])

        let second = TaskCancellationLog(), after = MCPTaskCancellationState { second.append($0) }
        after.register("synthetic-two")
        after.finish()
        after.cancel()
        XCTAssertTrue(second.snapshot().isEmpty)
    }
}
