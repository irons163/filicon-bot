import Foundation
import XCTest
@testable import FiliconMCP

private actor ReferenceInteractionRecorder {
    private(set) var methods: [String] = []
    func record(_ method: String) { methods.append(method) }
}

/// Opt-in compatibility check against an independently installed MCP
/// Everything reference server. The caller supplies only executable paths;
/// the stdio transport supplies its own minimal environment.
final class MCPReferenceServerLiveTests: XCTestCase {
    func testEverythingServerLegacyStdioCompatibility() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let node = environment["FILICON_MCP_REFERENCE_NODE"],
              let server = environment["FILICON_MCP_REFERENCE_SERVER"] else {
            throw XCTSkip("Set isolated MCP reference server paths to enable this test.")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-mcp-reference-legacy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The reference server supports both eras. This test-only proxy rejects
        // the modern probe so the real server receives legacy initialization.
        let proxy = directory.appending(path: "legacy-proxy.mjs")
        let script = #"""
        import { spawn } from 'node:child_process';
        import { createInterface } from 'node:readline';
        import { appendFileSync } from 'node:fs';
        const child = spawn(process.execPath, [process.argv[2]], { stdio: ['pipe', 'pipe', 'pipe'] });
        createInterface({ input: child.stdout }).on('line', line => {
          const message = JSON.parse(line);
          appendFileSync(process.argv[3], `server ${message.method ?? 'response'} ${message.id ?? ''}\n`);
          process.stdout.write(line + '\n');
        });
        child.stderr.pipe(process.stderr);
        child.on('exit', code => process.exit(code ?? 1));
        process.on('SIGTERM', () => { child.kill('SIGTERM'); process.exit(0); });
        createInterface({ input: process.stdin }).on('line', line => {
          const request = JSON.parse(line);
          appendFileSync(process.argv[3], `client ${request.method ?? 'response'} ${request.id ?? ''}\n`);
          if (request.method === 'server/discover') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request.id, error: { code: -32601, message: 'Legacy fixture' } }) + '\n');
          } else child.stdin.write(line + '\n');
        });
        """#
        try script.write(to: proxy, atomically: true, encoding: .utf8)
        let trace = directory.appending(path: "wire-methods.log")
        let transport = MCPStdioTransport(executable: node, arguments: [proxy.path, server, trace.path], workingDirectory: directory.path)
        let client = MCPClient(serverIdentifier: "reference-stdio-legacy", transport: transport, supportsLegacyStdioForm: true)
        var phase = "connect"
        do {
            try await client.connect()
            phase = "list tools"
            let tools = try await client.listTools()
            XCTAssertTrue(tools.contains { $0.name == "echo" })
            phase = "echo"
            let echo = try await client.callTool(name: "echo", arguments: .object(["message": .string("legacy-stdio-fixture")]))
            XCTAssertTrue(echo.content.contains { $0.text == "Echo: legacy-stdio-fixture" })
            phase = "read resource"
            let resource = try await client.readResource(uri: "demo://resource/dynamic/text/1")
            XCTAssertTrue(resource.contents.contains { $0.text?.contains("Resource 1:") == true })
            phase = "list prompts"
            let prompts = try await client.listPrompts(authority: .init())
            XCTAssertTrue(prompts.contains { $0.name == "simple-prompt" })
            let interactions = ReferenceInteractionRecorder()
            phase = "form"
            let form = try await client.callTool(name: "trigger-elicitation-request", arguments: .object([:])) { request in
                await interactions.record(request.method)
                return .result(.object(["action": .string("decline")]))
            }
            let methods = await interactions.methods
            XCTAssertEqual(methods, ["elicitation/create"])
            XCTAssertTrue(form.content.contains { $0.text?.contains("declined") == true })
        } catch {
            XCTFail("Legacy reference server failed at \(phase): \(error)")
            print("Reference server method trace: \((try? String(contentsOf: trace, encoding: .utf8)) ?? "unavailable")")
            await client.close()
            throw error
        }
        await client.close()
        let config = try MCPServerConfig(identifier: "reference-stdio-legacy", displayName: "Reference legacy stdio",
            transport: .stdio(executable: node, arguments: [proxy.path, server, trace.path], environmentReferences: [:], workingDirectory: directory.path))
        try await exerciseService(config)
    }

    private func verifyTaskWithInput(_ client: MCPClient) async throws {
        let interactions = ReferenceInteractionRecorder()
        let result = try await client.callTool(name: "simulate-research-query", arguments: .object([
            "topic": .string("synthetic compatibility test"), "ambiguous": .bool(true)
        ])) { request in
            await interactions.record(request.method)
            return .result(.object(["action": .string("decline")]))
        }
        let methods = await interactions.methods
        XCTAssertEqual(methods, ["elicitation/create"])
        XCTAssertTrue(result.content.contains { $0.text?.contains("User declined") == true })
    }

    /// Exercises transport routing independently of MCPClient. The test fixture
    /// declares task support only on these synthetic requests; the application
    /// does not advertise support for the extension yet.
    private func exerciseTaskRouting(_ transport: MCPHTTPTransport) async throws {
        let meta: MCPJSONValue = .object([
            "io.modelcontextprotocol/protocolVersion": .string(MCPProtocol.current),
            "io.modelcontextprotocol/clientInfo": .object(["name": .string("Filicon routing fixture"), "version": .string("1")]),
            "io.modelcontextprotocol/clientCapabilities": .object([
                "extensions": .object(["io.modelcontextprotocol/tasks": .object([:])]),
                "elicitation": .object(["form": .object([:])])
            ])
        ])
        let initial = try await transport.request(.init(id: 90_001, method: "tools/call", params: .object([
            "_meta": meta, "name": .string("simulate-research-query"),
            "arguments": .object(["topic": .string("synthetic routing test"), "ambiguous": .bool(false)])
        ])))
        XCTAssertNil(initial.error)
        let task = try XCTUnwrap(initial.result?.objectValue)
        XCTAssertEqual(task["resultType"]?.stringValue, "task")
        let taskID = try XCTUnwrap(task["taskId"]?.stringValue)
        let params: MCPJSONValue = .object(["_meta": meta, "taskId": .string(taskID)])
        let polled = try await transport.request(.init(id: 90_002, method: "tasks/get", params: params))
        XCTAssertNil(polled.error)
        XCTAssertEqual(polled.result?.objectValue?["taskId"]?.stringValue, taskID)
        let cancelled = try await transport.request(.init(id: 90_003, method: "tasks/cancel", params: params))
        XCTAssertNil(cancelled.error)
        let final = try await transport.request(.init(id: 90_004, method: "tasks/get", params: params))
        XCTAssertNil(final.error)
        XCTAssertEqual(final.result?.objectValue?["status"]?.stringValue, "cancelled")

        let interactive = try await transport.request(.init(id: 90_005, method: "tools/call", params: .object([
            "_meta": meta, "name": .string("simulate-research-query"),
            "arguments": .object(["topic": .string("synthetic interactive test"), "ambiguous": .bool(true)])
        ])))
        XCTAssertNil(interactive.error)
        let interactiveID = try XCTUnwrap(interactive.result?.objectValue?["taskId"]?.stringValue)
        let interactiveParams: MCPJSONValue = .object(["_meta": meta, "taskId": .string(interactiveID)])
        var pending: [String: MCPJSONValue]?
        for index in 0..<4 {
            try await Task.sleep(for: .milliseconds(1_100))
            let response = try await transport.request(.init(id: 90_010 + index, method: "tasks/get", params: interactiveParams))
            XCTAssertNil(response.error)
            if response.result?.objectValue?["status"]?.stringValue == "input_required" {
                pending = response.result?.objectValue
                break
            }
        }
        XCTAssertEqual(pending?["inputRequests"]?.objectValue?["clarification"]?.objectValue?["method"]?.stringValue, "elicitation/create")
        let update = try await transport.request(.init(id: 90_020, method: "tasks/update", params: .object([
            "_meta": meta, "taskId": .string(interactiveID),
            "inputResponses": .object(["clarification": .object(["action": .string("decline")])])
        ])))
        XCTAssertNil(update.error)
        var completed: [String: MCPJSONValue]?
        for index in 0..<4 {
            try await Task.sleep(for: .milliseconds(1_100))
            let response = try await transport.request(.init(id: 90_030 + index, method: "tasks/get", params: interactiveParams))
            XCTAssertNil(response.error)
            if response.result?.objectValue?["status"]?.stringValue == "completed" {
                completed = response.result?.objectValue
                break
            }
        }
        let content = completed?["result"]?.objectValue?["content"]?.arrayValue
        XCTAssertTrue(content?.contains { $0.objectValue?["text"]?.stringValue?.contains("User declined") == true } == true)
    }

    private func exerciseService(_ config: MCPServerConfig) async throws {
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in
            throw MCPError.unavailable("The reference server does not use secrets")
        }))
        do {
            try await service.replaceConfigs([config])
            let catalog = await service.catalog()
            XCTAssertTrue(catalog.tools.contains { $0.name == "echo" && $0.serverIdentifier == config.identifier })
            let version = try XCTUnwrap(catalog.configurationVersions[config.identifier])
            let marker = "filicon-service-\(UUID().uuidString)"
            let echo = try await service.callTool(server: config.identifier, name: "echo", arguments: .object(["message": .string(marker)]),
                                                  expectedConfigurationVersion: version, authority: .init())
            XCTAssertTrue(echo.content.contains { $0.text == "Echo: \(marker)" })
            if config.identifier != "reference-stdio-legacy" {
                let interactions = ReferenceInteractionRecorder()
                let task = try await service.callTool(server: config.identifier, name: "simulate-research-query",
                    arguments: .object(["topic": .string("synthetic service test"), "ambiguous": .bool(true)]),
                    expectedConfigurationVersion: version, authority: .init()) { request in
                        await interactions.record(request.method)
                        return .result(.object(["action": .string("decline")]))
                    }
                let methods = await interactions.methods
                XCTAssertEqual(methods, ["elicitation/create"])
                XCTAssertTrue(task.content.contains { $0.text?.contains("User declined") == true })
            }
            let resource = try await service.readResource(server: config.identifier, uri: "demo://resource/dynamic/text/1",
                                                          expectedConfigurationVersion: version, authority: .init()) { _ in
                .result(.object(["action": .string("cancel")]))
            }
            XCTAssertTrue(resource.contents.contains { $0.text?.contains("Resource 1:") == true })
            let prompts = try await service.listPrompts(server: config.identifier, expectedConfigurationVersion: version, authority: .init())
            XCTAssertTrue(prompts.contains { $0.name == "simple-prompt" })
            let prompt = try await service.getPrompt(server: config.identifier, name: "simple-prompt", arguments: [:],
                expectedConfigurationVersion: version, authority: .init()) { _ in .result(.object(["action": .string("cancel")])) }
            XCTAssertEqual(prompt.messages.first?.content.objectValue?["text"]?.stringValue,
                           "This is a simple prompt without arguments.")
            try await service.replaceConfigs([])
            do {
                _ = try await service.callTool(server: config.identifier, name: "echo", arguments: .object(["message": .string(marker)]),
                                               expectedConfigurationVersion: version, authority: .init())
                XCTFail("A removed reference server must not receive further requests")
            } catch MCPError.unknownServer { /* Expected after configuration removal. */ }
        } catch {
            try? await service.replaceConfigs([])
            throw error
        }
    }

    func testEverythingServerHTTPToolsResourcesAndPrompts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let node = environment["FILICON_MCP_REFERENCE_NODE"],
              let server = environment["FILICON_MCP_REFERENCE_SERVER"] else {
            throw XCTSkip("Set isolated MCP reference server paths to enable this test.")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-mcp-reference-http-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "start.mjs")
        let portFile = directory.appending(path: "port.txt")
        let transportModule = URL(fileURLWithPath: server).deletingLastPathComponent().appending(path: "transports/streamableHttp.js")
        let script = """
        import { pathToFileURL } from 'node:url';
        import { writeFileSync } from 'node:fs';
        const { createApp } = await import(pathToFileURL(process.argv[2]).href);
        const { app } = createApp();
        const listener = app.listen(0, '127.0.0.1', () => writeFileSync(process.argv[3], String(listener.address().port)));
        """
        try script.write(to: launcher, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [launcher.path, transportModule.path, portFile.path]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: portFile.path) && process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        let portText = try String(contentsOf: portFile, encoding: .utf8)
        let validPort = try XCTUnwrap(Int(portText))
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(validPort)/mcp"))
        let httpTransport = try MCPHTTPTransport(endpoint: endpoint)
        let client = MCPClient(serverIdentifier: "reference-everything-http", transport: httpTransport, supportsElicitationForm: true)
        do {
            try await client.connect()
            let mode = await client.mode
            XCTAssertEqual(mode, .modern, "Reference task coverage requires the modern protocol")
            let tools = try await client.listTools()
            XCTAssertTrue(tools.contains { $0.name == "echo" })
            let marker = "filicon-http-\(UUID().uuidString)"
            let output = try await client.callTool(name: "echo", arguments: .object(["message": .string(marker)]))
            XCTAssertFalse(output.isError)
            XCTAssertTrue(output.content.contains { $0.type == "text" && $0.text == "Echo: \(marker)" })
            let headerResult = try await client.callTool(name: "get-header-params", arguments: .object(["region": .string("test-region")]))
            XCTAssertFalse(headerResult.isError)
            let headerText = try XCTUnwrap(headerResult.content.first?.text)
            let headerJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(headerText.utf8)) as? [String: Any])
            XCTAssertEqual(headerJSON["region"] as? String, "test-region")
            XCTAssertEqual(headerJSON["regionHeader"] as? String, "test-region")
            let templates = try await client.listResourceTemplates(authority: .init())
            XCTAssertTrue(templates.contains { $0.uriTemplate == "demo://resource/dynamic/text/{resourceId}" })
            let resource = try await client.readResource(uri: "demo://resource/dynamic/text/1")
            XCTAssertTrue(resource.contents.contains { $0.text?.contains("Resource 1:") == true })
            let prompts = try await client.listPrompts(authority: .init())
            XCTAssertTrue(prompts.contains { $0.name == "simple-prompt" })
            let prompt = try await client.getPrompt(name: "simple-prompt", arguments: [:], authority: .init()) { _ in
                XCTFail("The reference prompt should not request interaction")
                return .result(.object(["action": .string("cancel")]))
            }
            XCTAssertEqual(prompt.messages.first?.content.objectValue?["text"]?.stringValue,
                           "This is a simple prompt without arguments.")
            let completion = try await client.completeArgument(reference: .prompt("completable-prompt"), name: "name", value: "Al",
                context: ["department": "Engineering"], authority: .init())
            XCTAssertEqual(completion.values, ["Alice"])
            let interactions = ReferenceInteractionRecorder()
            let form = try await client.callTool(name: "trigger-elicitation-request", arguments: .object([:])) { request in
                await interactions.record(request.method)
                return .result(.object(["action": .string("decline")]))
            }
            let methods = await interactions.methods
            XCTAssertEqual(methods, ["elicitation/create"])
            XCTAssertTrue(form.content.contains { $0.text?.contains("declined") == true })
            try await verifyTaskWithInput(client)
            try await exerciseTaskRouting(httpTransport)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        let config = try MCPServerConfig(identifier: "reference-http", displayName: "Reference HTTP",
                                         transport: .streamableHTTP(url: endpoint, headerReferences: [:]))
        try await exerciseService(config)
        let legacy = MCPClient(serverIdentifier: "reference-http-legacy", transport: try MCPHTTPTransport(endpoint: endpoint, legacy: true),
                               supportsElicitationForm: true)
        do {
            try await legacy.connect()
            let tools = try await legacy.listTools()
            XCTAssertTrue(tools.contains { $0.name == "echo" })
            let echo = try await legacy.callTool(name: "echo", arguments: .object(["message": .string("legacy-fixture")]))
            XCTAssertTrue(echo.content.contains { $0.text == "Echo: legacy-fixture" })
            let resource = try await legacy.readResource(uri: "demo://resource/dynamic/text/1")
            XCTAssertTrue(resource.contents.contains { $0.text?.contains("Resource 1:") == true })
            let prompts = try await legacy.listPrompts(authority: .init())
            XCTAssertTrue(prompts.contains { $0.name == "simple-prompt" })
            let interactions = ReferenceInteractionRecorder()
            let form = try await legacy.callTool(name: "trigger-elicitation-request", arguments: .object([:])) { request in
                await interactions.record(request.method)
                return .result(.object(["action": .string("decline")]))
            }
            let methods = await interactions.methods
            XCTAssertEqual(methods, ["elicitation/create"])
            XCTAssertTrue(form.content.contains { $0.text?.contains("declined") == true })
        } catch {
            await legacy.close()
            throw error
        }
        await legacy.close()
    }

    func testEverythingServerStdioToolsResourcesAndPrompts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let node = environment["FILICON_MCP_REFERENCE_NODE"],
              let server = environment["FILICON_MCP_REFERENCE_SERVER"] else {
            throw XCTSkip("Set isolated MCP reference server paths to enable this test.")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-mcp-reference-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = MCPStdioTransport(executable: node, arguments: [server], workingDirectory: directory.path)
        let client = MCPClient(serverIdentifier: "reference-everything", transport: transport, supportsModernStdioForm: true)
        do {
            try await client.connect()
            let mode = await client.mode
            XCTAssertEqual(mode, .modern, "Reference task coverage requires the modern protocol")
            let tools = try await client.listTools()
            XCTAssertTrue(tools.contains { $0.name == "echo" })
            let marker = "filicon-reference-\(UUID().uuidString)"
            let output = try await client.callTool(name: "echo", arguments: .object(["message": .string(marker)]))
            XCTAssertFalse(output.isError)
            XCTAssertTrue(output.content.contains { $0.type == "text" && $0.text == "Echo: \(marker)" })

            let templates = try await client.listResourceTemplates(authority: .init())
            XCTAssertTrue(templates.contains { $0.uriTemplate == "demo://resource/dynamic/text/{resourceId}" })
            let resource = try await client.readResource(uri: "demo://resource/dynamic/text/1")
            XCTAssertTrue(resource.contents.contains { $0.text?.contains("Resource 1:") == true })

            let prompts = try await client.listPrompts(authority: .init())
            XCTAssertTrue(prompts.contains { $0.name == "simple-prompt" })
            let prompt = try await client.getPrompt(name: "simple-prompt", arguments: [:], authority: .init()) { _ in
                XCTFail("The reference prompt should not request interaction")
                return .result(.object(["action": .string("cancel")]))
            }
            XCTAssertEqual(prompt.messages.first?.role, "user")
            XCTAssertEqual(prompt.messages.first?.content.objectValue?["text"]?.stringValue,
                           "This is a simple prompt without arguments.")
            let completion = try await client.completeArgument(reference: .prompt("completable-prompt"), name: "name", value: "Al",
                context: ["department": "Engineering"], authority: .init())
            XCTAssertEqual(completion.values, ["Alice"])
            let interactions = ReferenceInteractionRecorder()
            let form = try await client.callTool(name: "trigger-elicitation-request", arguments: .object([:])) { request in
                await interactions.record(request.method)
                return .result(.object(["action": .string("decline")]))
            }
            let methods = await interactions.methods
            XCTAssertEqual(methods, ["elicitation/create"])
            XCTAssertTrue(form.content.contains { $0.text?.contains("declined") == true })
            try await verifyTaskWithInput(client)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        let config = try MCPServerConfig(identifier: "reference-stdio", displayName: "Reference stdio",
            transport: .stdio(executable: node, arguments: [server], environmentReferences: [:], workingDirectory: directory.path))
        try await exerciseService(config)
    }
}
