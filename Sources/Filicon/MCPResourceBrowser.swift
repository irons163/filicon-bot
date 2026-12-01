import AppKit
import SwiftUI
import FiliconMCP
import FiliconDomain

struct MCPComposerDestination {
    let conversationID: UUID
    let accountID: String
    let accountGeneration: UInt64
    let scopeEpoch: UInt64
    let binding: DirectConversationAgentBinding?
}

enum MCPPromptInsertionOutcome: Equatable {
    case inserted, stale, unsupported, failed, uncertain, storageRecoveryNeeded
}

/// A browser is bound to its originating composer when opened from a chat.
@MainActor final class MCPResourceBrowserSession: ObservableObject, Identifiable {
    enum Section: Hashable { case resources, templates, prompts }
    struct TemplateField: Equatable {
        enum Kind: String, CaseIterable { case text, list, map }
        var included = true
        var kind: Kind = .text
        var value = ""
    }
    @Published var section: Section = .resources
    let id = UUID()
    let serverIdentifier: String
    let accountIdentifier: String
    let serverName: String
    let accountName: String
    let configurationVersion: UInt64
    let originalConfig: MCPServerConfig
    let originalSlot: MCPAccountSlot
    let definitionID: String
    let destination: MCPComposerDestination?
    private(set) var contentRevision: UInt64 = 0
    private let service: MCPService
    private let broker: AppMCPApprovalBroker
    private let authorization: MCPAuthorizationCoordinator
    private let lifetimeFence = MCPReplyFence()
    private var contentFence = MCPReplyFence()
    private var connectionAuthority = MCPReplyAuthority()
    private var operationFence: MCPReplyFence?
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private var resourceListFence: MCPReplyFence?
    private var promptListFence: MCPReplyFence?
    private var resourceListWatcher: Task<Void, Never>?
    private var promptListWatcher: Task<Void, Never>?
    private var resourceListMonitoringAvailable: Bool?
    private var promptListMonitoringAvailable: Bool?
    private var automaticRefresh: Task<Void, Never>?
    private var resourceUpdateLeases: [String: MCPResourceUpdateLease] = [:]
    private var resourceUpdateWatchers: [String: Task<Void, Never>] = [:]
    private let maximumWatchedResourceURIs = 64
    @Published private(set) var listChanged = false
    @Published private(set) var listMonitoringUnavailable = false
    @Published private(set) var resourceChanged = false
    @Published private(set) var checkingResourceChanges = false
    @Published private(set) var resourceMonitoringIncomplete = false
    @Published private(set) var prompts: [MCPPromptDescriptor] = []
    @Published private(set) var selectedPrompt: MCPPromptDescriptor?
    @Published private(set) var promptArguments: [String: String] = [:]
    @Published private(set) var promptResult: MCPPromptResult?
    @Published private(set) var completionAvailable = false
    @Published private(set) var completionArgument: String?
    @Published private(set) var completionResult: MCPCompletionResult?
    @Published private(set) var promptsLoaded = false
    @Published private(set) var templates: [MCPResourceTemplateDescriptor] = []
    @Published private(set) var selectedTemplate: MCPResourceTemplateDescriptor?
    @Published private(set) var templateVariables: [String] = []
    @Published private(set) var templateFields: [String: TemplateField] = [:]
    @Published private(set) var expandedTemplateURI: String?
    @Published private(set) var templateError: String?
    @Published private(set) var templatesLoaded = false
    private var parsedTemplate: MCPURITemplate?
    @Published private(set) var resources: [MCPResourceDescriptor] = []
    @Published private(set) var selected: MCPResourceDescriptor?
    @Published private(set) var contents: [MCPContent] = []
    @Published private(set) var activeTarget: MCPCallTarget?
    @Published private(set) var loading = false
    @Published private(set) var closed = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var hasRead = false
    @Published private(set) var error: String?

    init(config: MCPServerConfig, slot: MCPAccountSlot, definitionID: String, serverName: String,
         configurationVersion: UInt64, service: MCPService, broker: AppMCPApprovalBroker,
         authorization: MCPAuthorizationCoordinator, destination: MCPComposerDestination? = nil) {
        originalConfig = config; originalSlot = slot; self.definitionID = definitionID
        serverIdentifier = config.identifier; accountIdentifier = slot.accountKey
        self.serverName = serverName; accountName = slot.displayName
        self.configurationVersion = configurationVersion
        self.destination = destination
        self.service = service; self.broker = broker; self.authorization = authorization
    }

    func refresh() {
        guard !closed else { return }
        let (id, fence) = beginOperation()
        resources = []; selected = nil; contents = []; hasLoaded = false; hasRead = false
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                                 conversationIdentifier: self.id.uuidString)
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .resources, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .resources, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence)
                try authority.commit {}
                let values = try await service.listResources(server: serverIdentifier,
                    expectedConfigurationVersion: configurationVersion, authority: authority)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed else { return }
                resources = values; hasLoaded = true; finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func read(_ resource: MCPResourceDescriptor) {
        guard !closed, listIsCurrent(.resources), resources.contains(resource) else { return }
        listChanged = false
        readSelectedResource(resource)
    }

    private func readSelectedResource(_ resource: MCPResourceDescriptor) {
        let (id, fence) = beginOperation()
        selected = resource; contents = []; hasRead = false; resourceChanged = false
        resourceMonitoringIncomplete = false; checkingResourceChanges = false
        operation = Task { [weak self] in
            guard let self else { return }
            let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                             conversationIdentifier: self.id.uuidString)
            let arguments: MCPJSONValue = .object(["uri": .string(resource.uri), "request": .string(id.uuidString)])
            let target = await authorization.makeTarget(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                conversationIdentifier: self.id.uuidString, toolName: "resources/read", arguments: arguments,
                configurationVersion: configurationVersion)
            let replyFence = MCPReplyFence(), registration = UUID()
            guard await broker.register(target, id: registration, fence: replyFence, ticket: ticket) else {
                fail(MCPAuthorizationError.staleGeneration, id: id); return
            }
            defer { Task { await broker.unregister(target, id: registration) } }
            do {
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .resources, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .resources, available: lease.listMonitoringAvailable)
                let baseAuthority = lease.authority.adding(fence).adding(replyFence)
                let update = try await resourceWatch(uri: resource.uri, authority: baseAuthority)
                guard operationID == id, !closed, !Task.isCancelled else { update?.cancel(); return }
                if let update { observeResourceUpdate(update, uri: resource.uri) }
                var unavailable = Set<String>()
                if update == nil { unavailable.insert(resource.uri) }
                try Task.checkCancellation(); try resourceUpdateAuthority(base: baseAuthority).commit {}
                guard operationID == id, !closed else { return }
                activeTarget = target
                let handler: MCPServerRequestHandler = { [broker, serverName, accountName] request in
                    try await broker.handleElicitation(request, target: target, serverName: serverName, accountName: accountName,
                        argumentsSummary: MCPArgumentsSummary.make(.object(["uri": .string(resource.uri)])), ticket: ticket, replyFence: replyFence)
                }
                // A discovery read can reveal additional resource URIs. An
                // update may have happened before those subscriptions existed,
                // so publish only a later read made with their fences installed.
                for round in 0..<8 {
                    let readAuthority = resourceUpdateAuthority(base: baseAuthority)
                    try Task.checkCancellation(); try readAuthority.commit {}
                    let result = try await service.readResource(server: serverIdentifier, uri: resource.uri,
                        expectedConfigurationVersion: configurationVersion, authority: readAuthority,
                        serverRequestHandler: handler)
                    try Task.checkCancellation(); try readAuthority.commit {}
                    guard operationID == id, !closed else { return }
                    let returnedURIs = Set(result.contents.compactMap(\.uri))
                    // A resource absent from this checked response no longer
                    // needs a stream, even if an earlier response included it.
                    removeResourceUpdates(except: returnedURIs.union([resource.uri]))
                    let newURIs = returnedURIs.subtracting(resourceUpdateLeases.keys).subtracting(unavailable).sorted()
                    var addedWatch = false
                    for uri in newURIs {
                        if round == 7 || resourceUpdateLeases.count >= maximumWatchedResourceURIs {
                            unavailable.insert(uri); continue
                        }
                        checkingResourceChanges = true
                        let candidate = try await resourceWatch(uri: uri, authority: resourceUpdateAuthority(base: baseAuthority))
                        guard operationID == id, !closed, !Task.isCancelled else { candidate?.cancel(); return }
                        if let candidate {
                            observeResourceUpdate(candidate, uri: uri); addedWatch = true
                            try resourceUpdateAuthority(base: baseAuthority).commit {}
                        } else { unavailable.insert(uri) }
                    }
                    if addedWatch { continue }
                    let retained = returnedURIs.union([resource.uri])
                    removeResourceUpdates(except: retained)
                    let resultAuthority = resourceUpdateAuthority(base: lease.authority)
                    let incomplete = result.contents.contains { $0.uri == nil } ||
                        retained.contains { resourceUpdateLeases[$0] == nil }
                    try resultAuthority.commit {
                        guard operationID == id, !closed else { throw CancellationError() }
                        connectionAuthority = resultAuthority
                        contents = result.contents; hasRead = true; resourceMonitoringIncomplete = incomplete
                    }
                    finish(id)
                    return
                }
            } catch {
                if operationID == id, resourceUpdateLeases.values.contains(where: {
                    (try? MCPReplyAuthority().adding($0.fence).commit {}) == nil
                }) {
                    cancelOperation(); contents = []; hasRead = false; resourceChanged = true
                } else { fail(error, id: id) }
            }
        }
    }

    func refreshTemplates() {
        guard !closed else { return }
        let (id, fence) = beginOperation()
        templates = []; selectedTemplate = nil; templateVariables = []; templateFields = [:]
        parsedTemplate = nil; expandedTemplateURI = nil; templateError = nil; templatesLoaded = false
        completionArgument = nil; completionResult = nil; selected = nil; contents = []; hasRead = false
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                                 conversationIdentifier: self.id.uuidString)
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .resources, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .resources, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence)
                try authority.commit {}
                let values = try await service.listResourceTemplates(server: serverIdentifier,
                    expectedConfigurationVersion: configurationVersion, authority: authority)
                let supportsCompletion = try await service.supportsArgumentCompletion(server: serverIdentifier,
                    expectedConfigurationVersion: configurationVersion, authority: authority)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed else { return }
                templates = values; completionAvailable = supportsCompletion; templatesLoaded = true; finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func selectTemplate(_ descriptor: MCPResourceTemplateDescriptor) {
        guard !closed, listIsCurrent(.resources), templates.contains(descriptor) else { return }
        listChanged = false
        cancelOperation(); selectedTemplate = descriptor; selected = nil; contents = []; hasRead = false; error = nil
        parsedTemplate = nil; templateVariables = []; templateFields = [:]; expandedTemplateURI = nil; templateError = nil
        completionArgument = nil; completionResult = nil
        do {
            let template = try MCPURITemplate(descriptor.uriTemplate)
            parsedTemplate = template; templateVariables = template.variableNames
            templateFields = Dictionary(uniqueKeysWithValues: template.variableNames.map { ($0, TemplateField()) })
            updateTemplatePreview()
        } catch { templateError = String(error.localizedDescription.prefix(2_000)) }
    }

    func setTemplateField(_ name: String, value: String? = nil, kind: TemplateField.Kind? = nil, included: Bool? = nil) {
        guard !closed, !loading, var field = templateFields[name] else { return }
        invalidateContent()
        if let value { field.value = value }
        if let kind, kind != field.kind { field.kind = kind; field.value = "" }
        if let included { field.included = included }
        templateFields[name] = field; selected = nil; contents = []; hasRead = false
        completionArgument = nil; completionResult = nil; updateTemplatePreview()
    }

    private func updateTemplatePreview() {
        expandedTemplateURI = nil; templateError = nil
        guard let parsedTemplate else { return }
        do {
            var values: [String: MCPURITemplate.Value] = [:]
            for name in templateVariables {
                guard let field = templateFields[name], field.included else { continue }
                switch field.kind {
                case .text: values[name] = .string(field.value)
                case .list, .map:
                    guard let data = field.value.data(using: .utf8), data.count <= 1_024 * 1_024,
                          let json = try? JSONDecoder().decode(MCPJSONValue.self, from: data) else {
                        throw MCPError.malformedMessage("Enter a valid JSON list or object for the template value.")
                    }
                    if field.kind == .list, let items = json.arrayValue, items.allSatisfy({ $0.stringValue != nil }) {
                        values[name] = .list(items.compactMap(\.stringValue))
                    } else if field.kind == .map, let object = json.objectValue, object.values.allSatisfy({ $0.stringValue != nil }) {
                        values[name] = .map(object.keys.sorted().map { .init(name: $0, value: object[$0]!.stringValue!) })
                    } else { throw MCPError.malformedMessage("Template lists and object values must contain only strings.") }
                }
            }
            let uri = try parsedTemplate.expand(values)
            guard let components = URLComponents(string: uri), components.scheme != nil else {
                throw MCPError.malformedMessage("The expanded resource URI must be absolute.")
            }
            expandedTemplateURI = uri
        } catch { templateError = String(error.localizedDescription.prefix(2_000)) }
    }

    func readTemplate() {
        guard !closed, listIsCurrent(.resources), let template = selectedTemplate, templates.contains(template), let uri = expandedTemplateURI else { return }
        completionArgument = nil; completionResult = nil
        readSelectedResource(.init(uri: uri, name: template.title ?? template.name, description: template.description, mimeType: template.mimeType))
    }

    func requestTemplateSuggestions(for name: String) {
        guard !closed, listIsCurrent(.resources), completionAvailable, let template = selectedTemplate, templates.contains(template),
              let field = templateFields[name], field.included, field.kind == .text else { return }
        let context = templateFields.reduce(into: [String: String]()) { values, entry in
            if entry.key != name && entry.value.included && entry.value.kind == .text { values[entry.key] = entry.value.value }
        }
        let (id, fence) = beginOperation()
        completionArgument = nil; completionResult = nil
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                                 conversationIdentifier: self.id.uuidString)
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .resources, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .resources, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence)
                try authority.commit {}
                let result = try await service.completeArgument(server: serverIdentifier, reference: .resource(template.uriTemplate),
                    name: name, value: field.value, context: context, expectedConfigurationVersion: configurationVersion, authority: authority)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed, selectedTemplate == template else { return }
                completionArgument = name; completionResult = result; finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func useTemplateSuggestion(_ value: String, for name: String) {
        guard listIsCurrent(.resources), completionArgument == name, completionResult?.values.contains(value) == true else { return }
        setTemplateField(name, value: value)
    }

    func refreshPrompts() {
        guard !closed else { return }
        let (id, fence) = beginOperation()
        prompts = []; selectedPrompt = nil; promptArguments = [:]; promptResult = nil; promptsLoaded = false
        completionArgument = nil; completionResult = nil
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                                 conversationIdentifier: self.id.uuidString)
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .prompts, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .prompts, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence)
                try authority.commit {}
                let values = try await service.listPrompts(server: serverIdentifier,
                    expectedConfigurationVersion: configurationVersion, authority: authority)
                let supportsCompletion = try await service.supportsArgumentCompletion(server: serverIdentifier,
                    expectedConfigurationVersion: configurationVersion, authority: authority)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed else { return }
                prompts = values; completionAvailable = supportsCompletion; promptsLoaded = true; finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func selectPrompt(_ prompt: MCPPromptDescriptor) {
        guard !closed, listIsCurrent(.prompts), prompts.contains(prompt) else { return }
        listChanged = false
        cancelOperation(); selectedPrompt = prompt; promptArguments = [:]; promptResult = nil; error = nil
        completionArgument = nil; completionResult = nil
    }

    func setPromptArgument(_ value: String, for name: String) {
        guard !closed, !loading, selectedPrompt?.arguments.contains(where: { $0.name == name }) == true else { return }
        invalidateContent()
        promptArguments[name] = value
        promptResult = nil; completionArgument = nil; completionResult = nil
    }

    func requestSuggestions(for name: String) {
        guard !closed, listIsCurrent(.prompts), completionAvailable, let prompt = selectedPrompt, prompts.contains(prompt),
              prompt.arguments.contains(where: { $0.name == name }) else { return }
        let current = promptArguments[name] ?? ""
        let context = promptArguments.filter { entry in
            entry.key != name && prompt.arguments.contains(where: { $0.name == entry.key })
        }
        let (id, fence) = beginOperation()
        completionArgument = nil; completionResult = nil
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                                 conversationIdentifier: self.id.uuidString)
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .prompts, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .prompts, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence)
                try authority.commit {}
                let result = try await service.completeArgument(server: serverIdentifier, reference: .prompt(prompt.name),
                    name: name, value: current, context: context, expectedConfigurationVersion: configurationVersion, authority: authority)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed, selectedPrompt == prompt else { return }
                completionArgument = name; completionResult = result; finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func useSuggestion(_ value: String, for name: String) {
        guard listIsCurrent(.prompts), completionArgument == name, completionResult?.values.contains(value) == true else { return }
        setPromptArgument(value, for: name)
    }

    func getSelectedPrompt() {
        guard !closed, listIsCurrent(.prompts), let prompt = selectedPrompt, prompts.contains(prompt) else { return }
        var values: [String: String] = [:]
        for argument in prompt.arguments {
            if let value = promptArguments[argument.name] { values[argument.name] = value }
            else if argument.required { values[argument.name] = "" }
        }
        getPrompt(prompt, arguments: values)
    }

    private func getPrompt(_ prompt: MCPPromptDescriptor, arguments: [String: String]) {
        let (id, fence) = beginOperation()
        promptResult = nil; completionArgument = nil; completionResult = nil
        operation = Task { [weak self] in
            guard let self else { return }
            let ticket = await broker.ticket(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                                             conversationIdentifier: self.id.uuidString)
            let requestArguments: MCPJSONValue = .object(["name": .string(prompt.name),
                "arguments": .object(arguments.mapValues { .string($0) }), "request": .string(id.uuidString)])
            let target = await authorization.makeTarget(serverIdentifier: serverIdentifier, accountIdentifier: accountIdentifier,
                conversationIdentifier: self.id.uuidString, toolName: "prompts/get", arguments: requestArguments,
                configurationVersion: configurationVersion)
            let replyFence = MCPReplyFence(), registration = UUID()
            guard await broker.register(target, id: registration, fence: replyFence, ticket: ticket) else {
                fail(MCPAuthorizationError.staleGeneration, id: id); return
            }
            defer { Task { await broker.unregister(target, id: registration) } }
            do {
                let lease = try await service.browserContentLease(server: serverIdentifier, expectedConfigurationVersion: configurationVersion,
                    kind: .prompts, authority: ticket.authority.adding(lifetimeFence))
                try Task.checkCancellation()
                guard operationID == id, !closed else { return }
                observeList(lease.listFence, kind: .prompts, available: lease.listMonitoringAvailable)
                let authority = lease.authority.adding(fence).adding(replyFence)
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed else { return }
                activeTarget = target
                let result = try await service.getPrompt(server: serverIdentifier, name: prompt.name, arguments: arguments,
                    expectedConfigurationVersion: configurationVersion, authority: authority) { [broker, serverName, accountName] request in
                    let summary: MCPJSONValue = .object(["name": .string(prompt.name), "arguments": .object(arguments.mapValues { .string($0) })])
                    return try await broker.handleElicitation(request, target: target, serverName: serverName, accountName: accountName,
                        argumentsSummary: MCPArgumentsSummary.make(summary), ticket: ticket, replyFence: replyFence)
                }
                try Task.checkCancellation(); try authority.commit {}
                guard operationID == id, !closed else { return }
                try lease.authority.commit {
                    guard operationID == id, !closed else { throw CancellationError() }
                    connectionAuthority = lease.authority
                    promptResult = result
                }
                finish(id)
            } catch { fail(error, id: id) }
        }
    }

    func changeSection(_ newSection: Section) {
        guard !closed else { return }
        automaticRefresh?.cancel(); automaticRefresh = nil
        cancelOperation(); error = nil; resourceChanged = false; section = newSection
        listMonitoringUnavailable = (newSection == .prompts ? promptListMonitoringAvailable : resourceListMonitoringAvailable) == false
        selected = nil; contents = []; hasRead = false
        completionArgument = nil; completionResult = nil
        if newSection == .resources && !hasLoaded { refresh() }
        if newSection == .templates && !templatesLoaded { refreshTemplates() }
        if newSection == .prompts && !promptsLoaded { refreshPrompts() }
    }

    func close() {
        guard !closed else { return }
        resourceListWatcher?.cancel(); promptListWatcher?.cancel(); automaticRefresh?.cancel()
        resourceListWatcher = nil; promptListWatcher = nil; automaticRefresh = nil
        closed = true; listMonitoringUnavailable = false; lifetimeFence.invalidate(); cancelOperation()
        templates = []; selectedTemplate = nil; templateVariables = []; templateFields = [:]
        parsedTemplate = nil; expandedTemplateURI = nil; templateError = nil; templatesLoaded = false
        resources = []; selected = nil; contents = []; hasRead = false
        prompts = []; selectedPrompt = nil; promptArguments = [:]; promptResult = nil; promptsLoaded = false
        completionAvailable = false; completionArgument = nil; completionResult = nil
        Task { await broker.cancel(conversationID: id) }
    }

    private func beginOperation() -> (UUID, MCPReplyFence) {
        automaticRefresh?.cancel(); automaticRefresh = nil
        cancelOperation()
        let id = UUID(), fence = MCPReplyFence()
        operationID = id; operationFence = fence; loading = true; error = nil
        return (id, fence)
    }

    private func resourceWatch(uri: String, authority: MCPReplyAuthority) async throws -> MCPResourceUpdateLease? {
        guard !uri.isEmpty, uri.utf8.count <= 8_192 else { return nil }
        do {
            return try await service.watchResource(server: serverIdentifier, uri: uri,
                expectedConfigurationVersion: configurationVersion, authority: authority)
        } catch let failure as MCPError {
            switch failure {
            case .capabilityUnavailable: return nil
            case .rpc(let code, _) where [-32601, -32602, -32002].contains(code): return nil
            default: throw failure
            }
        }
    }

    private func observeResourceUpdate(_ update: MCPResourceUpdateLease, uri: String) {
        resourceUpdateLeases[uri] = update
        resourceUpdateWatchers[uri] = Task { [weak self, weak update] in
            guard let update else { return }
            await update.fence.waitForInvalidation()
            guard !Task.isCancelled, let self, !self.closed, self.resourceUpdateLeases[uri] === update else { return }
            self.cancelOperation(); self.contents = []; self.hasRead = false; self.resourceChanged = true
        }
    }

    private func resourceUpdateAuthority(base: MCPReplyAuthority) -> MCPReplyAuthority {
        resourceUpdateLeases.values.reduce(base) { $0.adding($1.fence) }
    }

    private func removeResourceUpdates(except retained: Set<String> = []) {
        for uri in resourceUpdateLeases.keys.filter({ !retained.contains($0) }) {
            resourceUpdateWatchers.removeValue(forKey: uri)?.cancel()
            resourceUpdateLeases.removeValue(forKey: uri)?.cancel()
        }
    }

    private func cancelOperation() {
        removeResourceUpdates()
        checkingResourceChanges = false; resourceMonitoringIncomplete = false
        invalidateContent()
        operationFence?.invalidate(); operationFence = nil
        operation?.cancel(); operation = nil; operationID = nil; activeTarget = nil; loading = false
    }

    private func finish(_ id: UUID) {
        guard operationID == id else { return }
        operationFence?.invalidate(); operationFence = nil; operation = nil
        operationID = nil; activeTarget = nil; loading = false; checkingResourceChanges = false
    }

    private func fail(_ failure: Error, id: UUID) {
        guard operationID == id, !closed else { return }
        removeResourceUpdates(); resourceMonitoringIncomplete = false
        error = String(failure.localizedDescription.prefix(2_000)); finish(id)
    }

    private func listIsCurrent(_ kind: MCPContentListKind) -> Bool {
        let fence = kind == .resources ? resourceListFence : promptListFence
        return fence.map { (try? MCPReplyAuthority().adding($0).commit {}) != nil } ?? true
    }

    private func observeList(_ fence: MCPReplyFence?, kind: MCPContentListKind, available: Bool?) {
        if kind == .resources { resourceListMonitoringAvailable = available }
        else { promptListMonitoringAvailable = available }
        let active = kind == .prompts ? section == .prompts : section != .prompts
        if active { listMonitoringUnavailable = available == false }
        guard let fence else { return }
        if kind == .resources, resourceListFence === fence { return }
        if kind == .prompts, promptListFence === fence { return }
        if kind == .resources { resourceListWatcher?.cancel(); resourceListFence = fence }
        else { promptListWatcher?.cancel(); promptListFence = fence }
        let watcher = Task { [weak self] in
            await fence.waitForInvalidation()
            guard !Task.isCancelled, let self, !self.closed else { return }
            self.observedListChange(kind, fence: fence)
        }
        if kind == .resources { resourceListWatcher = watcher } else { promptListWatcher = watcher }
    }

    private func observedListChange(_ kind: MCPContentListKind, fence: MCPReplyFence) {
        guard kind == .resources ? resourceListFence === fence : promptListFence === fence else { return }
        if kind == .resources {
            resourceListFence = nil; resourceListWatcher = nil
            resources = []; hasLoaded = false; templates = []; templatesLoaded = false
            selectedTemplate = nil; templateVariables = []; templateFields = [:]; parsedTemplate = nil
            expandedTemplateURI = nil; templateError = nil
        } else {
            promptListFence = nil; promptListWatcher = nil
            prompts = []; promptsLoaded = false; selectedPrompt = nil; promptArguments = [:]; promptResult = nil
        }
        let active = kind == .prompts ? section == .prompts : section != .prompts
        guard active else { return }
        cancelOperation(); selected = nil; contents = []; hasRead = false
        completionArgument = nil; completionResult = nil; resourceChanged = false; listChanged = true
        let selectedSection = section
        automaticRefresh?.cancel()
        automaticRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, !self.closed, self.section == selectedSection else { return }
            self.automaticRefresh = nil
            switch selectedSection {
            case .resources: self.refresh()
            case .templates: self.refreshTemplates()
            case .prompts: self.refreshPrompts()
            }
        }
    }

    /// Captured by a storage transaction; both the window and the exact
    /// reviewed result must still be valid when the transaction commits.
    func promptInsertionAuthority() -> MCPReplyAuthority {
        MCPReplyAuthority().adding(lifetimeFence).adding(contentFence).combining(connectionAuthority)
    }

    private func invalidateContent() {
        contentRevision &+= 1
        contentFence.invalidate()
        contentFence = MCPReplyFence()
        connectionAuthority = MCPReplyAuthority()
    }
}

struct MCPResourceBrowserView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var uiLocale
    @StateObject var session: MCPResourceBrowserSession
    @State private var insertionMessage: String?
    @State private var attachingResource = false
    @State private var insertingPrompt = false
    @State private var promptInsertionNeedsReview = false
    private let previewLimit = 100_000

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(localized(session.section == .prompts ? "Server prompts" : "Server resources")).font(.title2.bold())
                    Text(verbatim: "\(session.serverName) · \(session.accountName) · \(session.serverIdentifier)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button(localized("Close")) { dismiss() }
            }
            Picker(localized("Content type"), selection: Binding(get: { session.section }, set: { session.changeSection($0) })) {
                Text(localized("Resources")).tag(MCPResourceBrowserSession.Section.resources)
                Text(localized("Resource templates")).tag(MCPResourceBrowserSession.Section.templates)
                Text(localized("Prompts")).tag(MCPResourceBrowserSession.Section.prompts)
            }.pickerStyle(.segmented)
            Text(localized(session.destination != nil
                ? session.section == .prompts
                    ? "Review the result. Inserting turns saves them to this conversation but does not send them."
                    : "Review the result. Adding it as JSON changes the draft but does not send it."
                : session.section == .prompts
                    ? "Choose a prompt and provide its arguments. Review the result before copying it into a conversation."
                    : "Choose a resource to read. Its contents remain in this window and are not sent to a conversation."))
                .font(.caption).foregroundStyle(.secondary)
            if session.listChanged { Text(localized("The server list may have changed. Review it before using it."))
                .font(.caption).foregroundStyle(.secondary) }
            if session.resourceChanged { Text(localized("This resource may have changed. Read it again to review the latest content."))
                .font(.caption).foregroundStyle(.secondary) }
            if session.listMonitoringUnavailable { Text(localized("Live list updates are unavailable. Refresh to check for changes."))
                .font(.caption).foregroundStyle(.secondary) }
            if session.checkingResourceChanges { Text(localized("Checking returned resources for changes. The server may request input again."))
                .font(.caption).foregroundStyle(.secondary) }
            if session.resourceMonitoringIncomplete { Text(localized("Some resource changes cannot be monitored. Read again before using the contents."))
                .font(.caption).foregroundStyle(.secondary) }
            if let insertionMessage { Text(insertionMessage).font(.caption).foregroundStyle(.secondary) }
            if session.closed {
                Text(localized("This resource session is no longer available. Close and reopen it."))
            } else if session.section == .prompts {
                promptBrowser
            } else if session.section == .templates {
                templateBrowser
            } else {
                HStack {
                    Button(localized("Refresh")) { session.refresh() }.disabled(session.loading)
                    if session.loading { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let error = session.error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                HStack(alignment: .top, spacing: 12) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if session.hasLoaded && session.resources.isEmpty {
                                Text(localized("No resources available.")).foregroundStyle(.secondary)
                            }
                            ForEach(Array(session.resources.enumerated()), id: \.offset) { _, resource in
                                Button { session.read(resource) } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: resource.name).fontWeight(.medium)
                                        Text(verbatim: resource.uri).font(.caption.monospaced()).textSelection(.enabled)
                                        if let description = resource.description { Text(verbatim: description).font(.caption) }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                                .disabled(session.loading)
                            }
                        }
                    }.frame(minWidth: 200, idealWidth: 260, maxWidth: 320)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if let selected = session.selected {
                                Text(verbatim: selected.name).font(.headline)
                                Text(verbatim: selected.uri).font(.caption.monospaced()).textSelection(.enabled)
                            } else { Text(localized("Select a resource to read.")).foregroundStyle(.secondary) }
                            ForEach(model.pendingMCPForms.filter { $0.target == session.activeTarget }) { form in
                                MCPFormCard(presentation: form) { model.resolveMCPForm(form, resolution: $0) }
                            }
                            if session.hasRead && session.contents.isEmpty {
                                Text(localized("This resource returned no content.")).foregroundStyle(.secondary)
                            }
                            ForEach(Array(session.contents.enumerated()), id: \.offset) { index, content in
                                resourceContent(content, index: index)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxWidth: .infinity)
                }.frame(maxHeight: .infinity)
            }
        }
        .padding(20).frame(minWidth: 620, minHeight: 460)
        .task {
            if !session.loading && !session.closed {
                if session.section == .resources && !session.hasLoaded { session.refresh() }
                if session.section == .templates && !session.templatesLoaded { session.refreshTemplates() }
                if session.section == .prompts && !session.promptsLoaded { session.refreshPrompts() }
            }
        }
        .onDisappear { model.releaseMCPResourceBrowser(session) }
    }

    private var templateBrowser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(localized("Refresh")) { session.refreshTemplates() }.disabled(session.loading)
                if session.loading { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let error = session.error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
            HStack(alignment: .top, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if session.templatesLoaded && session.templates.isEmpty {
                            Text(localized("No resource templates available.")).foregroundStyle(.secondary)
                        }
                        ForEach(session.templates, id: \.uriTemplate) { template in
                            Button { session.selectTemplate(template) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: String((template.title ?? template.name).prefix(2_000))).fontWeight(.medium)
                                    Text(verbatim: String(template.uriTemplate.prefix(2_000))).font(.caption.monospaced())
                                    if let description = template.description { Text(verbatim: String(description.prefix(2_000))).font(.caption) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.bordered).disabled(session.loading)
                        }
                    }
                }.frame(minWidth: 200, idealWidth: 260, maxWidth: 320)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let template = session.selectedTemplate {
                            Text(verbatim: String((template.title ?? template.name).prefix(2_000))).font(.headline)
                            Text(verbatim: String(template.uriTemplate.prefix(2_000))).font(.caption.monospaced()).textSelection(.enabled)
                            if session.completionAvailable && !session.templateVariables.isEmpty {
                                Text(localized("Requesting suggestions sends entered text values to this server."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(session.templateVariables, id: \.self) { name in templateField(name) }
                            if let error = session.templateError { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                            if let uri = session.expandedTemplateURI {
                                Text(localized("Resolved URI")).font(.caption.bold())
                                Text(verbatim: uri).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            Button(localized("Read resource")) { session.readTemplate() }
                                .disabled(session.loading || session.expandedTemplateURI == nil)
                        } else { Text(localized("Select a resource template to fill in its variables.")).foregroundStyle(.secondary) }
                        ForEach(model.pendingMCPForms.filter { $0.target == session.activeTarget }) { form in
                            MCPFormCard(presentation: form) { model.resolveMCPForm(form, resolution: $0) }
                        }
                        if session.hasRead && session.contents.isEmpty { Text(localized("This resource returned no content.")).foregroundStyle(.secondary) }
                        ForEach(Array(session.contents.enumerated()), id: \.offset) { index, content in resourceContent(content, index: index) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxWidth: .infinity)
            }.frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private func templateField(_ name: String) -> some View {
        if let field = session.templateFields[name] {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).fontWeight(.medium)
                Toggle(localized("Include variable"), isOn: Binding(get: { session.templateFields[name]?.included ?? false },
                    set: { session.setTemplateField(name, included: $0) })).disabled(session.loading)
                    .accessibilityLabel(Text("\(localized("Include variable")): \(name)"))
                if field.included {
                    Picker(localized("Value type"), selection: Binding(get: { session.templateFields[name]?.kind ?? .text },
                        set: { session.setTemplateField(name, kind: $0) })) {
                        Text(localized("Text value")).tag(MCPResourceBrowserSession.TemplateField.Kind.text)
                        Text(localized("List (JSON)")).tag(MCPResourceBrowserSession.TemplateField.Kind.list)
                        Text(localized("Object (JSON)")).tag(MCPResourceBrowserSession.TemplateField.Kind.map)
                    }.disabled(session.loading)
                        .accessibilityLabel(Text("\(localized("Value type")): \(name)"))
                    if field.kind != .text {
                        Text(localized("Use a JSON list or object containing only string values."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextField(field.kind == .list ? "[\"one\", \"two\"]" : field.kind == .map ? "{\"key\": \"value\"}" : localized("Value"),
                        text: Binding(get: { session.templateFields[name]?.value ?? "" },
                            set: { session.setTemplateField(name, value: $0) }), axis: .vertical)
                        .lineLimit(2...8).disabled(session.loading).accessibilityLabel(Text(verbatim: name))
                    if field.kind == .text && session.completionAvailable {
                        Button(localized("Get suggestions")) { session.requestTemplateSuggestions(for: name) }
                            .disabled(session.loading)
                            .accessibilityLabel(Text("\(localized("Get suggestions")): \(name)"))
                        if session.completionArgument == name, let result = session.completionResult {
                            if result.values.isEmpty { Text(localized("No suggestions available.")).font(.caption).foregroundStyle(.secondary) }
                            ForEach(Array(result.values.enumerated()), id: \.offset) { _, suggestion in
                                Button { session.useTemplateSuggestion(suggestion, for: name) } label: {
                                    Text(verbatim: String(suggestion.prefix(500)) + (suggestion.count > 500 ? "…" : ""))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.bordered).disabled(session.loading)
                            }
                            if result.hasMore == true { Text(localized("More suggestions may be available.")).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }
    }

    private var promptBrowser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(localized("Refresh")) { session.refreshPrompts() }.disabled(session.loading)
                if session.loading { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let error = session.error { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
            HStack(alignment: .top, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if session.promptsLoaded && session.prompts.isEmpty {
                            Text(localized("No prompts available.")).foregroundStyle(.secondary)
                        }
                        ForEach(session.prompts, id: \.name) { prompt in
                            Button { session.selectPrompt(prompt) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: String((prompt.title ?? prompt.name).prefix(2_000))).fontWeight(.medium)
                                    if prompt.title != nil { Text(verbatim: String(prompt.name.prefix(2_000))).font(.caption.monospaced()) }
                                    if let description = prompt.description { Text(verbatim: String(description.prefix(2_000))).font(.caption) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.bordered).disabled(session.loading)
                        }
                    }
                }.frame(minWidth: 200, idealWidth: 260, maxWidth: 320)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let prompt = session.selectedPrompt {
                            Text(verbatim: String((prompt.title ?? prompt.name).prefix(2_000))).font(.headline)
                            if session.completionAvailable && !prompt.arguments.isEmpty {
                                Text(localized("Requesting suggestions sends entered argument values to this server."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(prompt.arguments, id: \.name) { argument in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: String((argument.title ?? argument.name).prefix(2_000))).fontWeight(.medium)
                                    if argument.required { Text(localized("Required argument")).font(.caption).foregroundStyle(.secondary) }
                                    if let description = argument.description { Text(verbatim: String(description.prefix(2_000))).font(.caption) }
                                    TextField(localized("Value"), text: Binding(
                                        get: { session.promptArguments[argument.name] ?? "" },
                                        set: { session.setPromptArgument($0, for: argument.name) }), axis: .vertical)
                                        .lineLimit(2...8).disabled(session.loading)
                                        .accessibilityLabel(Text(verbatim: argument.title ?? argument.name))
                                    if session.completionAvailable {
                                        Button(localized("Get suggestions")) { session.requestSuggestions(for: argument.name) }
                                            .disabled(session.loading)
                                            .accessibilityLabel(Text("\(localized("Get suggestions")): \(argument.title ?? argument.name)"))
                                    }
                                    if session.completionArgument == argument.name, let result = session.completionResult {
                                        if result.values.isEmpty { Text(localized("No suggestions available.")).font(.caption).foregroundStyle(.secondary) }
                                        ForEach(Array(result.values.enumerated()), id: \.offset) { _, suggestion in
                                            Button { session.useSuggestion(suggestion, for: argument.name) } label: {
                                                Text(verbatim: String(suggestion.prefix(500)) + (suggestion.count > 500 ? "…" : ""))
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }.buttonStyle(.bordered).disabled(session.loading)
                                        }
                                        if result.hasMore == true { Text(localized("More suggestions may be available.")).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                            Button(localized("Get prompt")) { session.getSelectedPrompt() }
                                .disabled(session.loading)
                        } else { Text(localized("Select a prompt to fill in its arguments.")).foregroundStyle(.secondary) }
                        ForEach(model.pendingMCPForms.filter { $0.target == session.activeTarget }) { form in
                            MCPFormCard(presentation: form) { model.resolveMCPForm(form, resolution: $0) }
                        }
                        if let result = session.promptResult {
                            if let description = result.description { Text(verbatim: String(description.prefix(2_000))) }
                            if session.destination != nil {
                                Button(localized("Insert prompt turns into conversation")) {
                                    insertingPrompt = true
                                    Task {
                                        let outcome = await model.insertMCPPromptTurns(session)
                                        switch outcome {
                                        case .inserted: insertionMessage = localized("Prompt turns inserted into the conversation.")
                                        case .stale: insertionMessage = localized("The conversation or server session changed. Reopen the browser and try again.")
                                        case .unsupported: insertionMessage = localized("This prompt contains content the selected model or attachment store cannot accept.")
                                        case .failed: insertionMessage = localized("Could not save the prompt turns.")
                                        case .uncertain:
                                            insertionMessage = localized("Could not verify whether the prompt was saved. Check the conversation before retrying.")
                                            promptInsertionNeedsReview = true
                                        case .storageRecoveryNeeded:
                                            insertionMessage = localized("Prompt turns were saved, but storage recovery is needed.")
                                            promptInsertionNeedsReview = true
                                        }
                                        insertingPrompt = false
                                    }
                                }.disabled(session.loading || insertingPrompt || promptInsertionNeedsReview || result.messages.isEmpty)
                                Text(localized("Inserts all roles as conversation turns without sending. Assistant turns come from the server, not the model."))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(localized("Embedded resources become text or attachments; resource links remain JSON text."))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(localized("Some providers do not support every role and media combination."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(Array(result.messages.enumerated()), id: \.offset) { _, message in
                                promptMessage(message)
                            }
                            Button(localized("Copy all as JSON")) {
                                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                                if let data = try? encoder.encode(result), let value = String(data: data, encoding: .utf8) {
                                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
                                }
                            }
                            if session.destination != nil {
                                Button(localized("Add prompt JSON to draft")) {
                                    insertionMessage = localized(model.insertMCPPromptJSON(session) ? "Added to draft." : "The draft or server session changed. Reopen the browser and try again.")
                                }.disabled(session.loading)
                                Text(localized("Roles and media remain JSON in one user message; they are not inserted as separate turns."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxWidth: .infinity)
            }.frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private func promptMessage(_ message: MCPPromptMessage) -> some View {
        let fields = message.content.objectValue ?? [:]
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: message.role).font(.caption.bold())
            Text(verbatim: fields["type"]?.stringValue ?? "").font(.caption).foregroundStyle(.secondary)
            if let text = fields["text"]?.stringValue {
                Text(verbatim: String(text.prefix(previewLimit))).textSelection(.enabled)
                if text.count > previewLimit { Text(localized(session.destination == nil
                    ? "Preview limited to the first 100,000 characters. Copy includes the full content."
                    : "Preview limited to the first 100,000 characters. Copy and insertion include the full content.")).font(.caption) }
                Button(localized("Copy")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
            } else {
                let value = prettyJSON(message.content)
                Text(verbatim: String(value.prefix(previewLimit))).textSelection(.enabled)
                if value.count > previewLimit { Text(localized(session.destination == nil
                    ? "Preview limited to the first 100,000 characters. Copy includes the full content."
                    : "Preview limited to the first 100,000 characters. Copy and insertion include the full content.")).font(.caption) }
                Button(localized("Copy")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private func prettyJSON(_ value: MCPJSONValue) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @ViewBuilder private func resourceContent(_ content: MCPContent, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let uri = content.uri { Text(verbatim: uri).font(.caption.monospaced()).textSelection(.enabled) }
            if let mime = content.mimeType { Text(verbatim: mime).font(.caption).foregroundStyle(.secondary) }
            if let value = content.text ?? content.data {
                if content.data != nil { Text(localized("Binary content (Base64)")).font(.caption) }
                Text(verbatim: String(value.prefix(previewLimit))).textSelection(.enabled)
                if value.count > previewLimit { Text(localized("Preview limited to the first 100,000 characters. Copy includes the full content.")).font(.caption).foregroundStyle(.secondary) }
                Button(localized("Copy")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string) }
                if session.destination != nil {
                    Button(localized("Add resource JSON to draft")) {
                        insertionMessage = localized(model.insertMCPResourceJSON(session, index: index) ? "Added to draft." : "The draft or server session changed. Reopen the browser and try again.")
                    }.disabled(session.loading)
                    if content.data != nil {
                        Text(localized("Binary data is added as Base64 text, not as a file attachment."))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(localized("Add binary as file attachment")) {
                            attachingResource = true
                            Task {
                                let result = await model.attachMCPResource(session, index: index)
                                insertionMessage = localized(result ? "File added to draft." : "Could not add this file. Check the selected model, content type, and session.")
                                attachingResource = false
                            }
                        }.disabled(session.loading || attachingResource)
                        Text(localized("Adding a file also adds its source and attachment details to the draft. File support depends on the selected model and provider."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    private func localized(_ key: String) -> String { FiliconLocalization.string(key, language: uiLocale.identifier) }
}
