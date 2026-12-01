import Foundation
import XCTest
@testable import FiliconMCP

final class MCPStdioReadTests: XCTestCase {
    func testClosedStdoutFailsPromptlyEvenWhileChildRemainsAlive() async throws {
        let script = "import os,sys,time; sys.stdin.readline(); os.close(1); time.sleep(4)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let finished = expectation(description: "closed stdout fails the request")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(6))
        }
        await fulfillment(of: [finished], timeout: 1.5)
        do { _ = try await request.value; XCTFail("Closed stdout must fail") } catch {}
        await transport.close()
    }

    func testProcessExitHasBoundedDrainWhenDescendantKeepsStdoutOpen() async throws {
        let script = """
        import os,sys,time
        sys.stdin.readline()
        if os.fork() == 0:
            time.sleep(6)
            os._exit(0)
        os._exit(17)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let finished = expectation(description: "stdout drain is bounded")
        let request = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(6))
        }
        await fulfillment(of: [finished], timeout: 4.5)
        do { _ = try await request.value; XCTFail("Exited child must fail") }
        catch { XCTAssertEqual(error as? MCPError, .processExited(17)) }
        await transport.close()
    }

    func testLargeStderrIsDrainedAndRetainsBoundedTail() async throws {
        let script = """
        import json,sys,time
        request = json.loads(sys.stdin.readline())
        sys.stderr.write('x' * 100000 + 'TAIL-MARKER'); sys.stderr.flush()
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        time.sleep(2)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(5))
        XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
        var stderr = ""
        for _ in 0..<100 {
            stderr = await transport.boundedStderr()
            if stderr.hasSuffix("TAIL-MARKER") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(stderr.hasSuffix("TAIL-MARKER"))
        XCTAssertLessThanOrEqual(stderr.utf8.count, MCPStdioTransport.maximumStderrBytes)
        await transport.close()
    }

    func testToolListChangeInvalidatesConnectionBeforeFollowingResponse() async throws {
        let script = """
        import json,sys,time
        request = json.loads(sys.stdin.readline())
        print(json.dumps({'jsonrpc':'2.0','method':'notifications/tools/list_changed'}), flush=True)
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("A changed tool list must invalidate the connection")
        } catch {
            guard case MCPError.unavailable(let message) = error else { XCTFail("Unexpected error: \(error)"); return }
            XCTAssertTrue(message.contains("tools changed"))
            XCTAssertTrue(message.contains("remote outcome"))
        }
        do {
            _ = try await transport.request(.init(id: 2, method: "test"), timeout: .seconds(1))
            XCTFail("A stale connection must remain closed")
        } catch {
            guard case MCPError.unavailable(let message) = error else { XCTFail("Unexpected error: \(error)"); return }
            XCTAssertTrue(message.contains("tools changed"))
        }
        await transport.close()
    }

    func testMalformedNotificationsAndUnsupportedRequestsDoNotHideBehindResponse() async throws {
        let messages = [
            #"{"jsonrpc":"1.0","method":"notifications/message"}"#,
            #"{"jsonrpc":"2.0","method":"notifications/message","params":[]}"#,
            #"{"jsonrpc":"2.0","method":"notifications/message","result":{}}"#,
            #"{"jsonrpc":"2.0","method":7}"#,
            #"{"jsonrpc":"2.0","id":null,"method":"notifications/message"}"#,
            #"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{}}"#
        ]
        let script = """
        import json,sys,time
        request = json.loads(sys.stdin.readline())
        print(sys.argv[1], flush=True)
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        time.sleep(1)
        """
        for message in messages {
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, message])
            do {
                _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
                XCTFail("Invalid or unsupported server message must not be masked: \(message)")
            } catch {}
            await transport.close()
        }
    }

    func testUnsupportedServerRequestExplicitlyClosesStdio() async throws {
        let script = """
        import sys,time
        sys.stdin.readline()
        print('{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{}}', flush=True)
        time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("Unsupported server requests must close the transport")
        } catch {
            XCTAssertEqual(error as? MCPError, .unavailable("Server requests over stdio are not supported. Refresh after updating the server or client."))
        }
        await transport.close()
    }

    func testIncompleteLineAtEOFIsRejected() async throws {
        let script = "import os,sys; sys.stdin.readline(); os.write(1, b'{\\\"jsonrpc\\\":\\\"2.0\\\"'); os._exit(0)"
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("Incomplete output must fail")
        } catch {
            guard case MCPError.malformedMessage = error else { XCTFail("Unexpected error: \(error)"); return }
        }
        await transport.close()
    }

    func testOversizeLineIsRejectedWhileReceiving() async throws {
        let script = """
        import os,sys,time
        sys.stdin.readline()
        data = b'x' * (4 * 1024 * 1024 + 1)
        sys.stdout.buffer.write(data); sys.stdout.buffer.flush()
        time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(8))
            XCTFail("Oversize output must fail")
        } catch { XCTAssertEqual(error as? MCPError, .outputLimitExceeded) }
        await transport.close()
    }

    func testExactlyMaximumSizeLineIsAccepted() async throws {
        let script = """
        import os,sys,time
        sys.stdin.readline()
        prefix = b'{"jsonrpc":"2.0","id":1,"result":{"text":"'
        suffix = b'"}}'
        data = prefix + b'x' * (4 * 1024 * 1024 - len(prefix) - len(suffix)) + suffix + b'\\n'
        sys.stdout.buffer.write(data); sys.stdout.buffer.flush()
        time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(10))
        let text = try XCTUnwrap(response.result?.objectValue?["text"]?.stringValue)
        let overhead = #"{"jsonrpc":"2.0","id":1,"result":{"text":""}}"#.utf8.count
        XCTAssertEqual(text.utf8.count, MCPStdioTransport.maximumMessageBytes - overhead)
        await transport.close()
    }

    func testServerNotificationsDoNotReplaceOrBreakResponses() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            request = json.loads(line)
            print(json.dumps({'jsonrpc':'2.0','method':'notifications/message','params':{'level':'info','data':'ready'}}), flush=True)
            print(json.dumps({'jsonrpc':'2.0','method':'notifications/example','params':{}}), flush=True)
            print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}), flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        do {
            let first = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            let second = try await transport.request(.init(id: 2, method: "test"), timeout: .seconds(3))
            XCTAssertEqual(first.result, .object(["ok": .bool(true)]))
            XCTAssertEqual(second.result, .object(["ok": .bool(true)]))
        } catch { XCTFail("Notifications must not prevent a response: \(error)") }
        await transport.close()
    }

    func testCompleteResponseIsDeliveredWhenChildImmediatelyExits() async throws {
        let script = """
        import json,os,sys
        request = json.loads(sys.stdin.readline())
        data = json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}).encode() + b'\\n'
        os.write(1, data)
        os._exit(0)
        """
        for _ in 0..<20 {
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
            do {
                let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
                XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
            } catch { XCTFail("A complete response written before exit must be delivered: \(error)") }
            await transport.close()
        }
    }

    func testFragmentedLargeResponseIsReassembledInOrder() async throws {
        let script = """
        import json,os,sys,time
        request = json.loads(sys.stdin.readline())
        data = (json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'text':'ab中文' * 30000}}, ensure_ascii=False) + '\\n').encode()
        for offset in range(0, len(data), 1024):
            os.write(1, data[offset:offset+1024])
        time.sleep(1)
        """
        for _ in 0..<4 {
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
            do {
                let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(5))
                XCTAssertEqual(response.result?.objectValue?["text"], .string(String(repeating: "ab中文", count: 30_000)))
            } catch { XCTFail("Fragmented response must remain ordered: \(error)") }
            await transport.close()
        }
    }
}
