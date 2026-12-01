import Foundation
import FiliconDomain

enum ProviderCatalogWireFormat: Sendable { case openAI, chatGPTPlan, openRouter, anthropic, gemini, ollama }

actor ProviderModelCatalog {
    private static let maximumResponseBytes = 2_000_000
    private let providerID: ProviderID
    private let baseURL: URL
    private let format: ProviderCatalogWireFormat
    private let fallback: [AIModel]
    private let credential: CredentialResolver?
    private let session: URLSession
    private let ttl: TimeInterval
    private var cached: ProviderModelCatalogSnapshot?
    private var generation: UInt64 = 0

    init(providerID: ProviderID, baseURL: URL, format: ProviderCatalogWireFormat, fallback: [AIModel],
         credential: CredentialResolver?, session: URLSession, ttl: TimeInterval = 15 * 60) {
        self.providerID = providerID; self.baseURL = baseURL; self.format = format; self.fallback = fallback
        self.credential = credential; self.session = session; self.ttl = max(5, min(ttl, 24 * 60 * 60))
    }

    func snapshot(forceRefresh: Bool = false) async -> ProviderModelCatalogSnapshot {
        if !forceRefresh, let cached, Date().timeIntervalSince(cached.fetchedAt) < ttl { return cached }
        generation &+= 1; let current = generation
        do {
            let result = try await fetch()
            let models = format == .chatGPTPlan ? result : result.sorted { $0.id.rawValue < $1.id.rawValue }
            let snapshot = ProviderModelCatalogSnapshot(models: models, source: .dynamic)
            if generation == current { cached = snapshot }
            return generation == current ? snapshot : (cached ?? snapshot)
        } catch is CancellationError {
            let value = cached ?? .init(models: fallback, source: .builtInFallback, isStale: true, errorDescription: "cancelled")
            return value
        } catch {
            guard generation == current else { return cached ?? .init(models: fallback, source: .builtInFallback, isStale: true, errorDescription: "superseded refresh") }
            let description = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            let credentialIssue = (error as? any ProviderCredentialFailure)?.providerCredentialIssue
            if var cached {
                cached.isStale = true
                cached.errorDescription = description
                cached.credentialIssue = credentialIssue
                self.cached = cached
                return cached
            }
            let value = ProviderModelCatalogSnapshot(models: fallback, source: .builtInFallback, isStale: true,
                errorDescription: description, credentialIssue: credentialIssue)
            if generation == current { cached = value }; return value
        }
    }

    private func fetch() async throws -> [AIModel] {
        try Task.checkCancellation()
        let endpoint: URL
        switch format {
        case .openAI, .chatGPTPlan, .openRouter: endpoint = baseURL.appending(path: "models")
        case .anthropic: endpoint = baseURL.appending(path: "v1/models").appending(queryItems: [.init(name: "limit", value: "1000")])
        case .gemini: endpoint = baseURL.appending(path: "v1beta/models").appending(queryItems: [.init(name: "pageSize", value: "1000")])
        case .ollama: endpoint = baseURL.appending(path: "api/tags")
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"; request.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = try await credential?() ?? ""
        // Credential resolution can wait for Keychain after the caller has
        // cancelled. Do not initiate a late authenticated catalog request.
        try Task.checkCancellation()
        switch format {
        case .openAI, .chatGPTPlan, .openRouter:
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        case .anthropic:
            if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-api-key") }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .gemini: if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-goog-api-key") }
        case .ollama: break
        }
        let data = try await Self.readData(request, session: session)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProviderError.invalidResponse }
        let models = try parse(root)
        guard !models.isEmpty, models.count <= 1_000 else { throw ProviderError.catalog("model count is empty or exceeds 1000") }
        guard format == .ollama else { return models }
        let advertised = (root["models"] as? [[String: Any]] ?? []).compactMap { row -> ModelID? in
            guard row["capabilities"] is [String],
                  let name = row["name"] as? String ?? row["model"] as? String else { return nil }
            return ModelID(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try await resolveOllamaCapabilities(models, advertised: Set(advertised))
    }

    private static func readData(_ request: URLRequest, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, let finalURL = http.url, let endpoint = request.url else {
            throw ProviderError.invalidResponse
        }
        guard sameOrigin(endpoint, finalURL) else { throw ProviderError.catalog("cross-origin redirect rejected") }
        // Providers may echo some or all of the submitted credential in error bodies.
        guard (200..<300).contains(http.statusCode) else { throw ProviderError.httpStatus(http.statusCode) }
        guard http.mimeType == nil || http.mimeType == "application/json" || http.mimeType?.hasSuffix("+json") == true else { throw ProviderError.catalog("unexpected content type") }
        let limit = Self.maximumResponseBytes
        guard http.expectedContentLength <= Int64(limit) else { throw ProviderError.catalog("response exceeds 2 MB") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ProviderError.catalog("response exceeds 2 MB") }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    private func resolveOllamaCapabilities(_ models: [AIModel], advertised: Set<ModelID>) async throws -> [AIModel] {
        let pending = models.indices.filter { !advertised.contains(models[$0].id) }
        let endpoint = baseURL.appending(path: "api/show")
        let session = session
        var resolved = models
        for offset in stride(from: 0, to: pending.count, by: 8) {
            try Task.checkCancellation()
            await withTaskGroup(of: (Int, AIModelCapabilities?).self) { group in
                for index in pending[offset..<min(offset + 8, pending.count)] {
                    let modelID = models[index].id
                    group.addTask {
                        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
                        request.httpMethod = "POST"
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.setValue("application/json", forHTTPHeaderField: "Accept")
                        request.httpBody = try? JSONEncoder().encode(["model": modelID.rawValue])
                        guard !Task.isCancelled, let data = try? await Self.readData(request, session: session),
                              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                              let capabilities = root["capabilities"] as? [String] else { return (index, nil) }
                        return (index, Self.ollamaCapabilities(capabilities))
                    }
                }
                for await (index, capabilities) in group {
                    if let capabilities { resolved[index].capabilities = capabilities }
                }
            }
        }
        try Task.checkCancellation()
        return resolved
    }

    private static func ollamaCapabilities(_ values: [String]) -> AIModelCapabilities {
        let caps = Set(values)
        var inputs: Set<AIModelModality> = [.text]
        if caps.contains("vision") { inputs.insert(.image) }
        if caps.contains("tools") { inputs.insert(.tools) }
        return .init(inputModalities: inputs,
                     reasoningEfforts: caps.contains("thinking") ? [.disabled, .low, .medium, .high] : [.disabled])
    }

    private func parse(_ root: [String: Any]) throws -> [AIModel] {
        let rows: [[String: Any]]
        switch format {
        case .openAI, .openRouter, .anthropic: rows = root["data"] as? [[String: Any]] ?? []
        case .chatGPTPlan, .gemini, .ollama: rows = root["models"] as? [[String: Any]] ?? []
        }
        guard rows.count <= 1_000 else { throw ProviderError.catalog("model count exceeds 1000") }
        var seen = Set<String>(), result: [AIModel] = []
        for row in rows {
            let rawID: String?
            switch format {
            case .chatGPTPlan:
                guard row["visibility"] as? String == "list" else { continue }
                rawID = row["slug"] as? String
            case .gemini: rawID = (row["name"] as? String)?.replacingOccurrences(of: "models/", with: "")
            case .ollama: rawID = row["name"] as? String ?? row["model"] as? String
            default: rawID = row["id"] as? String
            }
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
                  id.utf8.count <= 256, seen.insert(id).inserted else { continue }
            if case .openAI = format {
                let value = id.lowercased()
                let nonChatModels = ["embedding", "moderation", "whisper", "transcribe", "tts", "dall-e", "image-", "audio-"]
                guard !nonChatModels.contains(where: value.contains) else { continue }
            }
            if case .gemini = format {
                let methods = Set(row["supportedGenerationMethods"] as? [String] ?? [])
                guard methods.contains("generateContent") || methods.contains("streamGenerateContent") else { continue }
            }
            let display: String
            switch format {
            case .openRouter: display = bounded(row["name"] as? String) ?? id
            case .chatGPTPlan, .anthropic: display = bounded(row["display_name"] as? String) ?? id
            case .gemini: display = bounded(row["displayName"] as? String) ?? id
            default: display = id
            }
            let context: Int?, output: Int?, capabilities: AIModelCapabilities
            switch format {
            case .openRouter:
                context = boundedInt(row["context_length"])
                output = boundedInt((row["top_provider"] as? [String: Any])?["max_completion_tokens"])
                let architecture = row["architecture"] as? [String: Any]
                var inputs = modalities(architecture?["input_modalities"] as? [String]); inputs.insert(.text)
                var outputs = modalities(architecture?["output_modalities"] as? [String]); outputs.insert(.text)
                let parameters = Set(row["supported_parameters"] as? [String] ?? [])
                let efforts: Set<ReasoningEffort> = parameters.contains("reasoning") || parameters.contains("reasoning_effort") ? [.disabled, .low, .medium, .high] : [.disabled]
                capabilities = .init(inputModalities: inputs.union(parameters.contains("tools") ? [.tools] : []), outputModalities: outputs, reasoningEfforts: efforts)
            case .gemini:
                context = boundedInt(row["inputTokenLimit"]); output = boundedInt(row["outputTokenLimit"])
                let methods = Set(row["supportedGenerationMethods"] as? [String] ?? [])
                capabilities = .init(inputModalities: methods.contains("generateContent") ? [.text, .image, .audio, .video, .document, .tools] : [.text], reasoningEfforts: inferredEfforts(id))
            case .ollama:
                context = nil; output = nil
                capabilities = Self.ollamaCapabilities(row["capabilities"] as? [String] ?? [])
            case .openAI:
                context = nil; output = nil
                let value = id.lowercased(), multimodal = knownOpenAIFrontierModel(value) || value.contains("gpt-4o") || value.contains("gpt-4.1") || value.contains("gpt-5") || value.hasPrefix("o")
                capabilities = .init(inputModalities: multimodal ? [.text, .image, .document, .tools] : [.text], reasoningEfforts: inferredEfforts(id))
            case .chatGPTPlan:
                context = boundedInt(row["context_window"]); output = boundedInt(row["max_output_tokens"])
                var inputs = modalities(row["input_modalities"] as? [String]).intersection([.text, .image, .document])
                inputs.insert(.text)
                // The plan accepts inline PDFs for models that accept images.
                if inputs.contains(.image) { inputs.insert(.document) }
                if row["supports_tools"] as? Bool != false { inputs.insert(.tools) }
                let levels = (row["supported_reasoning_levels"] as? [[String: Any]] ?? []).compactMap { entry in
                    (entry["effort"] as? String).flatMap(ReasoningEffort.init(rawValue:))
                }
                capabilities = .init(inputModalities: inputs, reasoningEfforts: Set(levels).union([.disabled]))
            case .anthropic:
                context = nil; output = nil; capabilities = .init(inputModalities: [.text, .image, .document, .tools], reasoningEfforts: inferredEfforts(id))
            }
            result.append(.init(id: ModelID(rawValue: id), displayName: display, capabilities: capabilities,
                                contextWindow: context, maximumOutputTokens: output,
                                isDeprecated: (row["deprecated"] as? Bool) == true))
        }
        return result
    }

    private func inferredEfforts(_ id: String) -> Set<ReasoningEffort> {
        let value = id.lowercased()
        switch format {
        case .openAI where knownOpenAIFrontierModel(value): return [.disabled, .low, .medium, .high, .xhigh, .max]
        case .openAI where value.hasPrefix("o") || value.contains("gpt-5"): return [.disabled, .minimal, .low, .medium, .high]
        case .anthropic where value.contains("claude-3-7") || value.contains("claude-4"): return [.disabled, .low, .medium, .high]
        case .gemini where value.contains("2.5") || value.contains("3-"): return [.disabled, .low, .medium, .high]
        default: return [.disabled]
        }
    }

    private func knownOpenAIFrontierModel(_ id: String) -> Bool {
        ["gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
         "gpt-6-astra", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-sol", "gpt-6-luna"].contains(id)
    }

    private func modalities(_ values: [String]?) -> Set<AIModelModality> {
        Set((values ?? []).compactMap { AIModelModality(rawValue: $0 == "file" ? "document" : $0) })
    }
    private func bounded(_ value: String?) -> String? { guard let value, !value.isEmpty, value.utf8.count <= 512 else { return nil }; return value }
    private func boundedInt(_ value: Any?) -> Int? { guard let value = value as? Int, (1...10_000_000).contains(value) else { return nil }; return value }
    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? defaultPort(lhs)) == (rhs.port ?? defaultPort(rhs))
    }
    private static func defaultPort(_ url: URL) -> Int { url.scheme?.lowercased() == "https" ? 443 : 80 }
}
