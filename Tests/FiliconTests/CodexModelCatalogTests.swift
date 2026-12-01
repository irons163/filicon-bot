import Foundation
import Testing
import FiliconDomain
@testable import FiliconProviderKit

private final class CatalogRunner: CLIProcessRunning, @unchecked Sendable {
    enum Mode { case pages, duplicate, repeatedCursor, invalid, rpcError, hang }
    let mode: Mode
    private let lock = NSLock()
    private var frames: [[String: Any]] = []
    private var invocation: CLIProcessRequest?
    private var stopped = false
    init(_ mode: Mode) { self.mode = mode }
    func snapshot() -> ([[String: Any]], CLIProcessRequest?, Bool) { lock.withLock { (frames, invocation, stopped) } }
    func events(for request: CLIProcessRequest) -> AsyncThrowingStream<CLIProcessEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func events(for request: CLIProcessRequest, input: AsyncStream<Data>) -> AsyncThrowingStream<CLIProcessEvent, Error> {
        lock.withLock { invocation = request }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    func emit(_ value: [String: Any]) throws {
                        let data = try JSONSerialization.data(withJSONObject: value) + Data([10])
                        continuation.yield(.standardOutput(Data(data.prefix(5))))
                        continuation.yield(.standardOutput(Data(data.dropFirst(5))))
                    }
                    for await bytes in input {
                        let frame = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                        self.lock.withLock { self.frames.append(frame) }
                        guard let method = frame["method"] as? String else { continue }
                        if method == "initialize" {
                            if self.mode != .hang { try emit(["id": 1, "result": [:]]) }
                        } else if method == "model/list" {
                            let id = try #require(frame["id"] as? Int)
                            if self.mode == .rpcError { try emit(["id": id, "error": ["message": "Fixture catalog failure"]]); continue }
                            let first = ["id": "legacy-alias", "model": "model-a", "displayName": "Model A", "hidden": false,
                                "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "high"], ["reasoningEffort": "max"], ["reasoningEffort": "ultra"]]] as [String: Any]
                            let other = ["id": "model-b", "displayName": "Model B"] as [String: Any]
                            let hidden = ["id": "hidden-model", "hidden": true] as [String: Any]
                            switch self.mode {
                            case .pages:
                                try emit(["id": id, "result": id == 2 ? ["data": [first, hidden], "nextCursor": "page-2"] : ["data": [other], "nextCursor": NSNull()]])
                            case .duplicate:
                                try emit(["id": id, "result": ["data": [first, first], "nextCursor": NSNull()]])
                            case .repeatedCursor:
                                try emit(["id": id, "result": ["data": [], "nextCursor": "same"]])
                            case .invalid:
                                try emit(["id": id, "result": ["data": [["id": "unsafe\nmodel"]], "nextCursor": NSNull()]])
                            default: break
                            }
                        }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel(); self.lock.withLock { self.stopped = true } }
        }
    }
}

@Suite("Codex CLI model catalog")
struct CodexModelCatalogTests {
    private let path = URL(fileURLWithPath: "/fixture/codex")

    @Test func readsPaginatedModelCatalogWithConservativeCapabilities() async throws {
        let runner = CatalogRunner(.pages)
        let models = try await CodexModelCatalog(executableURL: path, runner: runner).load()
        #expect(models.map(\.id.rawValue) == ["codex-default", "model-a", "model-b"])
        #expect(models.map(\.displayName) == ["Codex CLI default", "Model A", "Model B"])
        #expect(models[1].capabilities.reasoningEfforts == [.disabled, .low, .high, .max])
        #expect(!models[0].capabilities.reasoningEfforts.contains(.max))
        #expect(models[2].capabilities.reasoningEfforts == [.disabled])
        #expect(models.allSatisfy { $0.capabilities.inputModalities == [.text] })
        let (frames, invocation, _) = runner.snapshot()
        let queries = frames.filter { $0["method"] as? String == "model/list" }
        #expect(queries.count == 2)
        #expect((queries[1]["params"] as? [String: Any])?["cursor"] as? String == "page-2")
        let request = try #require(invocation)
        #expect(request.arguments.contains("features.code_mode_host=false"))
        #expect(request.arguments.contains("features.hooks=false"))
        #expect(request.arguments.contains("sandbox_mode=\"read-only\""))
        #expect(request.workingDirectoryURL?.lastPathComponent.hasPrefix("filicon-codex-catalog-") == true)
        #expect(!FileManager.default.fileExists(atPath: try #require(request.workingDirectoryURL?.path)))
    }

    @Test(arguments: [CatalogRunner.Mode.duplicate, .repeatedCursor, .invalid])
    fileprivate func malformedCatalogFailsClosed(mode: CatalogRunner.Mode) async {
        await #expect(throws: ProviderError.invalidResponse) {
            _ = try await CodexModelCatalog(executableURL: path, runner: CatalogRunner(mode)).load()
        }
    }

    @Test func reportsTheCatalogErrorWithoutInventingModels() async {
        await #expect(throws: ProviderError.transport("Fixture catalog failure")) {
            _ = try await CodexModelCatalog(executableURL: path, runner: CatalogRunner(.rpcError)).load()
        }
    }

    @Test func registryLabelsLiveCatalogAndReportsFailures() async throws {
        let registry = ProviderRegistry()
        await registry.register(CodexCLIProvider(executableURL: path, runner: CatalogRunner(.pages)))
        let snapshot = try #require(await registry.modelCatalog(providerID: "codex-cli"))
        #expect(snapshot.source == .dynamic)
        #expect(!snapshot.isStale)
        #expect(snapshot.models.map(\.id.rawValue) == ["codex-default", "model-a", "model-b"])
        await registry.register(CodexCLIProvider(executableURL: path, runner: CatalogRunner(.rpcError)))
        let failed = try #require(await registry.modelCatalog(providerID: "codex-cli", forceRefresh: true))
        #expect(failed.source == .builtInFallback)
        #expect(failed.isStale)
        #expect(failed.models.map(\.id.rawValue) == ["codex-default"])
        #expect(failed.errorDescription?.contains("Fixture catalog failure") == true)
    }

    @Test func timeoutCancelsTheCatalogProcess() async throws {
        let runner = CatalogRunner(.hang)
        await #expect(throws: ProviderError.transport("Codex model catalog timed out.")) {
            _ = try await CodexModelCatalog(executableURL: path, runner: runner, timeout: .milliseconds(50)).load()
        }
        for _ in 0..<100 where !runner.snapshot().2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(runner.snapshot().2)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILICON_CODEX_CATALOG_LIVE_TEST"] == "1"))
    func installedCodexReturnsItsOwnModelCatalog() async throws {
        let executable = try #require(CodexCLIProvider.discoverExecutable())
        let provider = CodexCLIProvider(executableURL: executable)
        let models = try await provider.models()
        #expect(models.first?.id.rawValue == "codex-default")
        #expect(models.count > 1)
        let registry = ProviderRegistry()
        await registry.register(provider)
        let snapshot = try #require(await registry.modelCatalog(providerID: "codex-cli"))
        #expect(snapshot.source == .dynamic)
        #expect(!snapshot.isStale)
        #expect(snapshot.models.map(\.id) == models.map(\.id))
    }
}
