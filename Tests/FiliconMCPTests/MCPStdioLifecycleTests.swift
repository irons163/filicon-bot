import Foundation
import XCTest
@testable import FiliconMCP

private actor StdioResolverGate {
    private var entered = false
    private var released = false
    private(set) var calls = 0
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func resolve() async -> String {
        calls += 1
        entered = true
        for waiter in entryWaiters { waiter.resume() }
        entryWaiters.removeAll()
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        return "fixture"
    }

    func waitForEntry() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

final class MCPStdioLifecycleTests: XCTestCase {
    func testPartialRequestCancellationDoesNotAppendAnotherJSONLine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-partial-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("ready"), result = root.appendingPathComponent("result")
        let script = """
        import json,os,signal,sys,time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        data = os.read(0, 4096)
        open(sys.argv[1], 'w').write('ready')
        time.sleep(0.4)
        while True:
            chunk = os.read(0, 65536)
            if not chunk: break
            data += chunk
        with open(sys.argv[2] + '.tmp', 'w') as output:
            json.dump({'cancel': b'notifications/cancelled' in data, 'newline': data.endswith(b'\\n')}, output)
        os.replace(sys.argv[2] + '.tmp', sys.argv[2])
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, ready.path, result.path])
        let request = Task { try await transport.request(.init(id: 1, method: "tools/call",
            params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(5)) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
        request.cancel()
        do { _ = try await request.value; XCTFail("Cancelled request must fail") } catch {}
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: result.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [String: Bool])
        XCTAssertEqual(object["cancel"], false)
        XCTAssertEqual(object["newline"], false)
        await transport.close()
    }

    func testCancellationNotificationOnlyForCompletedNonInitializeRequest() async throws {
        for (method, id) in [("tools/call", 1), ("tools/call", 9_007_199_254_740_993), ("initialize", 1)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-cancel-notification-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let ready = root.appendingPathComponent("ready"), result = root.appendingPathComponent("result")
            let script = """
            import os,signal,sys
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            sys.stdin.readline()
            open(sys.argv[1], 'w').write('ready')
            line = sys.stdin.readline()
            with open(sys.argv[2] + '.tmp', 'w') as output: output.write(line if line else 'eof')
            os.replace(sys.argv[2] + '.tmp', sys.argv[2])
            """
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, ready.path, result.path])
            let request = Task { try await transport.request(.init(id: id, method: method), timeout: .seconds(5)) }
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
            try await Task.sleep(for: .milliseconds(100))
            request.cancel()
            do { _ = try await request.value; XCTFail("Cancelled request must fail") } catch {}
            for _ in 0..<200 where !FileManager.default.fileExists(atPath: result.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let data = try Data(contentsOf: result)
            if method == "initialize" {
                XCTAssertEqual(String(decoding: data, as: UTF8.self), "eof")
            } else {
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object["method"] as? String, "notifications/cancelled")
                XCTAssertEqual((object["params"] as? [String: Any])?["requestId"] as? Int, id)
            }
            await transport.close()
        }
    }

    func testEarlyResponseCannotSucceedWhenRequestWriteFails() async throws {
        let script = """
        import os,sys,time
        os.read(0, 1)
        print('{"jsonrpc":"2.0","id":1,"result":{"unexpected":true}}', flush=True)
        os.close(0)
        time.sleep(0.5)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test",
                params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(3))
            XCTFail("An incomplete request write cannot succeed")
        } catch {}
        await transport.close()
    }

    func testCancellingQueuedNotificationDoesNotCloseActiveRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-queued-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("ready"), resume = root.appendingPathComponent("resume")
        let script = """
        import json,os,sys,time
        open(sys.argv[1], 'w').write('ready')
        while not os.path.exists(sys.argv[2]): time.sleep(0.01)
        request = json.loads(sys.stdin.buffer.readline())
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, ready.path, resume.path])
        let request = Task { try await transport.request(.init(id: 1, method: "test",
            params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(5)) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
        try await Task.sleep(for: .milliseconds(100))
        let finished = expectation(description: "queued notification can be cancelled")
        let notification = Task {
            defer { finished.fulfill() }
            try await transport.notify(.init(method: "test"))
        }
        try await Task.sleep(for: .milliseconds(100))
        notification.cancel()
        await fulfillment(of: [finished], timeout: 1)
        do { try await notification.value; XCTFail("Cancelled notification must fail") } catch {}
        try Data().write(to: resume)
        let response = try await request.value
        XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
        await transport.close()
    }

    func testConcurrentLargeRequestsRemainSeparateJSONLines() async throws {
        let script = """
        import json,sys
        for line in sys.stdin.buffer:
            request = json.loads(line)
            payload = request['params']['payload']
            valid = payload == str(request['id']) * 200000
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'valid':valid}}), flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        try await withThrowingTaskGroup(of: MCPRPCResponse.self) { group in
            for id in 1...8 {
                group.addTask {
                    try await transport.request(.init(id: id, method: "test",
                        params: .object(["payload": .string(String(repeating: String(id), count: 200_000))])),
                        timeout: .seconds(8))
                }
            }
            var count = 0
            for try await response in group {
                XCTAssertEqual(response.result, .object(["valid": .bool(true)]))
                count += 1
            }
            XCTAssertEqual(count, 8)
        }
        await transport.close()
    }

    func testBrokenPipeReturnsErrorWithoutSignallingHost() async throws {
        let script = "import os,time; os.close(0); time.sleep(0.5)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test",
                params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(3))
            XCTFail("A broken pipe must fail the request")
        } catch {}
        await transport.close()
    }

    func testCancellationWhenChildDoesNotReadLargeRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-cancel-write-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let script = "import sys,time; open(sys.argv[1], 'w').write('ready'); time.sleep(3)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let finished = expectation(description: "cancel finishes a blocked write")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test",
                params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(8))
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        await fulfillment(of: [finished], timeout: 1.5)
        do { _ = try await request.value; XCTFail("Cancelled request must fail") } catch {}
        do {
            _ = try await transport.request(.init(id: 2, method: "test"), timeout: .seconds(1))
            XCTFail("A partial request must close its connection")
        } catch {}
        await transport.close()
    }

    func testCancellationWhenChildDoesNotReadLargeNotification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-cancel-notify-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let script = "import sys,time; open(sys.argv[1], 'w').write('ready'); time.sleep(3)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let finished = expectation(description: "cancel finishes a blocked notification")
        let notification = Task {
            defer { finished.fulfill() }
            try await transport.notify(.init(method: "test", params: .object([
                "payload": .string(String(repeating: "x", count: 1_000_000))
            ])))
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try await Task.sleep(for: .milliseconds(100))
        notification.cancel()
        await fulfillment(of: [finished], timeout: 1.5)
        do { try await notification.value; XCTFail("Cancelled notification must fail") } catch {}
        await transport.close()
    }

    func testTimeoutWhenChildDoesNotReadLargeRequest() async throws {
        let script = "import time; time.sleep(3)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let finished = expectation(description: "blocked write respects request deadline")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test",
                params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])),
                timeout: .milliseconds(250))
        }
        await fulfillment(of: [finished], timeout: 1.5)
        do { _ = try await request.value; XCTFail("Unanswered request must time out") }
        catch { XCTAssertEqual(error as? MCPError, .timeout) }
        await transport.close()
    }

    func testCloseWhenChildDoesNotReadLargeRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-blocked-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let script = "import sys,time; open(sys.argv[1], 'w').write('ready'); time.sleep(3)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let request = Task { try await transport.request(.init(id: 1, method: "test",
            params: .object(["payload": .string(String(repeating: "x", count: 1_000_000))])), timeout: .seconds(8)) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try await Task.sleep(for: .milliseconds(100))
        let finished = expectation(description: "close is not blocked by pipe write")
        let close = Task { await transport.close(); finished.fulfill() }
        await fulfillment(of: [finished], timeout: 1.5)
        await close.value
        do { _ = try await request.value; XCTFail("Closed request must fail") } catch {}
    }

    func testCancelledStartupDoesNotCancelAnotherWaitingRequest() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            request = json.loads(line)
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        """
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script],
            environmentReferences: ["FIXTURE": "key"], secretResolver: { _ in await gate.resolve() })
        let finished = expectation(description: "cancelled startup finishes")
        let first = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
        }
        await gate.waitForEntry()
        let second = Task { try await transport.request(.init(id: 2, method: "test"), timeout: .seconds(3)) }
        first.cancel()
        await fulfillment(of: [finished], timeout: 0.5)
        await gate.release()
        do { _ = try await first.value; XCTFail("Cancelled request must fail") } catch {}
        let response = try await second.value
        XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
        await transport.close()
    }

    func testCloseUnblocksNotificationWhenResolverDoesNotCooperate() async throws {
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/false", environmentReferences: ["FIXTURE": "key"],
            secretResolver: { _ in await gate.resolve() })
        let finished = expectation(description: "notification finishes after close")
        let notification = Task {
            defer { finished.fulfill() }
            try await transport.notify(.init(method: "notifications/initialized"))
        }
        await gate.waitForEntry()
        await transport.close()
        await fulfillment(of: [finished], timeout: 0.5)
        await gate.release()
        do { try await notification.value; XCTFail("A closed notification must fail") } catch {}
    }

    func testCloseUnblocksRequestWhenResolverDoesNotCooperate() async throws {
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/false", environmentReferences: ["FIXTURE": "key"],
            secretResolver: { _ in await gate.resolve() })
        let finished = expectation(description: "request finishes after close")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(5))
        }
        await gate.waitForEntry()
        await transport.close()
        await fulfillment(of: [finished], timeout: 0.5)
        await gate.release()
        do { _ = try await request.value; XCTFail("A closed request must fail") } catch {}
    }

    func testTimeoutIncludesSuspendedEnvironmentResolution() async throws {
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/false", environmentReferences: ["FIXTURE": "key"],
            secretResolver: { _ in await gate.resolve() })
        let finished = expectation(description: "request reaches its deadline")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test"), timeout: .milliseconds(80))
        }
        await gate.waitForEntry()
        await fulfillment(of: [finished], timeout: 1)
        await gate.release()
        do { _ = try await request.value; XCTFail("A timed out request must fail") }
        catch { XCTAssertEqual(error as? MCPError, .timeout) }
        await transport.close()
    }

    func testTimeoutAfterSendingClosesTheProcess() async throws {
        let script = "import sys,time; sys.stdin.readline(); time.sleep(30)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .milliseconds(200))
            XCTFail("An unanswered request must time out")
        } catch { XCTAssertEqual(error as? MCPError, .timeout) }
        do {
            _ = try await transport.request(.init(id: 2, method: "test"), timeout: .seconds(1))
            XCTFail("The timed out connection must be closed")
        } catch {}
        await transport.close()
    }

    func testConcurrentRequestsShareOneProcessWhileResolverIsSuspended() async throws {
        let script = """
        import json,os,sys
        for line in sys.stdin:
            request = json.loads(line)
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'pid':os.getpid()}}), flush=True)
        """
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script],
            environmentReferences: ["FIXTURE": "key"], secretResolver: { _ in await gate.resolve() })
        let first = Task { try await transport.request(.init(id: 1, method: "test", params: nil), timeout: .seconds(3)) }
        await gate.waitForEntry()
        let second = Task { try await transport.request(.init(id: 2, method: "test", params: nil), timeout: .seconds(3)) }
        try await Task.sleep(for: .milliseconds(100))
        await gate.release()
        do {
            let firstResult = try await first.value
            let secondResult = try await second.value
            XCTAssertEqual(firstResult.result, secondResult.result)
            let calls = await gate.calls
            XCTAssertEqual(calls, 1)
        } catch {
            XCTFail("Concurrent requests should share one child: \(error)")
        }
        await transport.close()
    }

    func testCancellationWhileResolvingEnvironmentNeverStartsChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", "import sys; open(sys.argv[1], 'w').write('started')", marker.path],
            environmentReferences: ["FIXTURE": "key"], secretResolver: { _ in await gate.resolve() })
        let request = Task { try await transport.request(.init(id: 1, method: "test", params: nil), timeout: .seconds(3)) }
        await gate.waitForEntry()
        request.cancel()
        await gate.release()
        do { _ = try await request.value; XCTFail("A cancelled request must not start a child") } catch {}
        // A mistakenly launched child needs time to execute before cleanup kills it.
        try await Task.sleep(for: .milliseconds(300))
        await transport.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCloseWhileResolvingEnvironmentNeverStartsChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-lifecycle-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let script = """
        import json,sys
        open(sys.argv[1], 'w').write('started')
        for line in sys.stdin:
            request = json.loads(line)
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{}}), flush=True)
        """
        let gate = StdioResolverGate()
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path],
            environmentReferences: ["FIXTURE": "key"], secretResolver: { _ in await gate.resolve() })
        let request = Task { try await transport.request(.init(id: 1, method: "test", params: nil), timeout: .seconds(3)) }
        await gate.waitForEntry()
        await transport.close()
        await gate.release()
        do { _ = try await request.value; XCTFail("A closed transport must not start or send") } catch {}
        await transport.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}
