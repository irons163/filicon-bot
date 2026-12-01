import Foundation
import FiliconDomain

/// Reads the installed CLI's picker catalog without inspecting its credentials.
/// A listed model is not proof that the signed-in account can run it.
struct CodexModelCatalog: Sendable {
    let executableURL: URL
    let runner: any CLIProcessRunning
    var timeout: Duration = .seconds(15)

    static let defaultModel = AIModel(id: "codex-default", displayName: "Codex CLI default",
        capabilities: AIModelCapabilities(reasoningEfforts: [.disabled, .minimal, .low, .medium, .high, .xhigh]))

    private static let arguments = ["app-server", "--listen", "stdio://",
        "-c", "web_search=\"disabled\"", "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\""]
        + CodexExecBridge.disabledFeatures.flatMap { ["-c", "features.\($0)=false"] }

    func load() async throws -> [AIModel] {
        try await withThrowingTaskGroup(of: [AIModel].self) { group in
            group.addTask { try await readCatalog() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ProviderError.transport("Codex model catalog timed out.")
            }
            defer { group.cancelAll() }
            guard let models = try await group.next() else { throw ProviderError.invalidResponse }
            return models
        }
    }

    private func readCatalog() async throws -> [AIModel] {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-codex-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = AsyncStream<Data>.makeStream()
        defer { input.continuation.finish() }
        let process = CLIProcessRequest(executableURL: executableURL,
            arguments: Self.arguments, standardInput: Data(),
            workingDirectoryURL: directory)
        func send(_ value: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            guard data.count <= 1_024 * 1_024 else { throw ProviderError.invalidResponse }
            input.continuation.yield(data + Data([0x0A]))
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "filicon", "title": "Filicon", "version": "0.1.0"]]])
        var lines = JSONLineBuffer()
        var expected = 1, pageCount = 0
        var cursors: Set<String> = [], seen: Set<String> = ["codex-default"]
        // The inference invocation uses the installed CLI's built-in default.
        var models = [Self.defaultModel]
        for try await event in runner.events(for: process, input: input.stream) {
            try Task.checkCancellation()
            guard case .standardOutput(let data) = event else { continue }
            for frame in try lines.append(data) {
                if frame["method"] != nil {
                    // A read-only catalog query has no server-initiated requests.
                    guard frame["id"] == nil else { throw ProviderError.invalidResponse }
                    continue
                }
                guard let id = frame["id"] as? Int, id == expected else { throw ProviderError.invalidResponse }
                if let error = frame["error"] as? [String: Any] {
                    let message = error["message"] as? String ?? "Unable to read Codex model catalog."
                    throw ProviderError.transport(String(message.prefix(2_048)))
                }
                guard let result = frame["result"] as? [String: Any] else { throw ProviderError.invalidResponse }
                if id == 1 {
                    try send(["method": "initialized", "params": [:]])
                    try send(["id": 2, "method": "model/list", "params": ["limit": 100, "includeHidden": false]])
                    expected = 2
                    continue
                }
                guard let entries = result["data"] as? [[String: Any]], entries.count <= 1_000 else { throw ProviderError.invalidResponse }
                pageCount += 1
                guard pageCount <= 16 else { throw ProviderError.invalidResponse }
                for entry in entries {
                    if let hidden = entry["hidden"] {
                        guard let hidden = hidden as? Bool else { throw ProviderError.invalidResponse }
                        if hidden { continue }
                    }
                    guard let rawID = (entry["model"] as? String) ?? (entry["id"] as? String),
                          !rawID.isEmpty, rawID.count <= 256,
                          rawID == rawID.trimmingCharacters(in: .whitespacesAndNewlines),
                          rawID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { throw ProviderError.invalidResponse }
                    guard seen.insert(rawID).inserted else { throw ProviderError.invalidResponse }
                    let display = entry["displayName"] as? String ?? rawID
                    guard !display.isEmpty, display.count <= 256,
                          display.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { throw ProviderError.invalidResponse }
                    var efforts: Set<ReasoningEffort> = []
                    if let value = entry["supportedReasoningEfforts"], !(value is NSNull) {
                        guard let supported = value as? [[String: Any]], supported.count <= 100 else { throw ProviderError.invalidResponse }
                        for effort in supported {
                            guard let name = effort["reasoningEffort"] as? String else { throw ProviderError.invalidResponse }
                            if let recognized = ReasoningEffort(rawValue: name) { efforts.insert(recognized) }
                        }
                    }
                    // The current CLI provider's transport accepts text only.
                    models.append(AIModel(id: ModelID(rawValue: rawID), displayName: display,
                        capabilities: AIModelCapabilities(reasoningEfforts: efforts)))
                    guard models.count <= 1_001 else { throw ProviderError.invalidResponse }
                }
                guard let cursorValue = result["nextCursor"], !(cursorValue is NSNull) else { return models }
                guard let cursor = cursorValue as? String, !cursor.isEmpty, cursor.utf8.count <= 4_096,
                      cursors.insert(cursor).inserted, pageCount < 16 else { throw ProviderError.invalidResponse }
                expected += 1
                try send(["id": expected, "method": "model/list", "params": ["limit": 100, "includeHidden": false, "cursor": cursor]])
            }
        }
        try Task.checkCancellation()
        throw ProviderError.truncated("Codex app-server exited before returning its model catalog")
    }
}
