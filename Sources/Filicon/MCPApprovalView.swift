import Foundation
import SwiftUI
import FiliconDomain
import FiliconMCP

struct MCPApprovalPresentation: Identifiable, Sendable, Equatable {
    let request: MCPApprovalRequest
    let serverName: String
    let accountName: String
    let argumentsSummary: String
    let policy: MCPDispatchPolicy
    var id: UUID { request.id }
}

struct MCPFormPresentation: Identifiable, Sendable, Equatable {
    let id: UUID
    let target: MCPCallTarget
    let serverName: String
    let accountName: String
    let argumentsSummary: String
    let form: MCPElicitationForm
    let expiresAt: Date
    var isLegacyStdioScopeInferred = false
    var urlRequest: MCPElicitationURL? = nil
    var urlOpened = false
    var retriesOriginalRequest = false
    var serverReportedCompletion = false
}

enum AppMCPFormDecision: Sendable {
    case accepted(MCPJSONValue)
    case acceptedURL
    case declined
    case cancelled
    case invalidated
}
enum AppMCPFormResolution: Sendable, Equatable {
    case submit([String: MCPJSONValue])
    case openURL
    case continueURL
    case decline
    case cancel
}

enum AppMCPApprovalDecision: Sendable {
    case resolution(MCPApprovalResolution)
    case expired
    case cancelled
}

struct MCPRegistrationTicket: Sendable {
    let global: UInt64
    let conversation: UInt64
    let server: UInt64
    let account: UInt64
    let globalFence: MCPReplyFence
    let conversationFence: MCPReplyFence
    let serverFence: MCPReplyFence
    let accountFence: MCPReplyFence

    var authority: MCPReplyAuthority {
        MCPReplyAuthority().adding(globalFence).adding(conversationFence).adding(serverFence).adding(accountFence)
    }

    func protect(_ reply: MCPServerReply) -> MCPServerReply {
        reply.guarded(by: globalFence).guarded(by: conversationFence).guarded(by: serverFence).guarded(by: accountFence)
    }
}

actor AppMCPApprovalBroker {
    private static let maximumPendingForms = 20
    typealias ChangeHandler = @Sendable ([MCPApprovalPresentation]) -> Void
    typealias RevisionedChangeHandler = @Sendable (UInt64, [MCPApprovalPresentation]) -> Void
    typealias FormChangeHandler = @Sendable (UInt64, [MCPFormPresentation]) -> Void
    private struct Pending {
        let token: UUID
        let presentation: MCPApprovalPresentation
        let continuation: CheckedContinuation<AppMCPApprovalDecision, Never>
        let expiry: Task<Void, Never>
    }

    private var pending: [UUID: Pending] = [:]
    private var approvalRevision: UInt64 = 0
    private struct PendingForm {
        let token: UUID
        var presentation: MCPFormPresentation
        let continuation: CheckedContinuation<AppMCPFormDecision, Never>
        let expiry: Task<Void, Never>
        let handoffAuthority: MCPReplyAuthority?
        let handoffFence: MCPReplyFence
        let invalidationWatch: Task<Void, Never>?
        let completionWatch: Task<Void, Never>?
        var openingURL = false
    }
    private var pendingForms: [UUID: PendingForm] = [:]
    private var formRevision: UInt64 = 0
    private var knownTargets = Set<MCPCallTarget>()
    private var activeReplyFences: [MCPCallTarget: [UUID: MCPReplyFence]] = [:]
    private var globalRevision: UInt64 = 0
    private var conversationRevisions: [String: UInt64] = [:]
    private var serverRevisions: [String: UInt64] = [:]
    private var retiredCatalogVersions: [String: UInt64] = [:]
    private struct ServerAccount: Hashable { let server: String; let account: String }
    private var accountRevisions: [ServerAccount: UInt64] = [:]
    private var globalReplyFence = MCPReplyFence()
    private var conversationReplyFences: [String: MCPReplyFence] = [:]
    private var serverReplyFences: [String: MCPReplyFence] = [:]
    private var accountReplyFences: [ServerAccount: MCPReplyFence] = [:]
    private let onChange: RevisionedChangeHandler
    private let onFormsChange: FormChangeHandler

    init(onChange: @escaping ChangeHandler = { _ in }) {
        self.onFormsChange = { _, _ in }; self.onChange = { _, values in onChange(values) }
    }

    init(onFormsChange: @escaping FormChangeHandler, onChange: @escaping ChangeHandler = { _ in }) {
        self.onFormsChange = onFormsChange; self.onChange = { _, values in onChange(values) }
    }

    init(onFormsChange: @escaping FormChangeHandler, onRevisionedChange: @escaping RevisionedChangeHandler) {
        self.onFormsChange = onFormsChange; self.onChange = onRevisionedChange
    }

    func register(_ target: MCPCallTarget) { knownTargets.insert(target) }

    func ticket(serverIdentifier: String, accountIdentifier: String, conversationIdentifier: String) -> MCPRegistrationTicket {
        let accountKey = ServerAccount(server: serverIdentifier, account: accountIdentifier)
        let conversationFence = conversationReplyFences[conversationIdentifier] ?? MCPReplyFence()
        let serverFence = serverReplyFences[serverIdentifier] ?? MCPReplyFence()
        let accountFence = accountReplyFences[accountKey] ?? MCPReplyFence()
        conversationReplyFences[conversationIdentifier] = conversationFence
        serverReplyFences[serverIdentifier] = serverFence
        accountReplyFences[accountKey] = accountFence
        return .init(global: globalRevision, conversation: conversationRevisions[conversationIdentifier, default: 0],
                     server: serverRevisions[serverIdentifier, default: 0], account: accountRevisions[accountKey, default: 0],
                     globalFence: globalReplyFence, conversationFence: conversationFence, serverFence: serverFence, accountFence: accountFence)
    }

    func register(_ target: MCPCallTarget, id: UUID, fence: MCPReplyFence, ticket: MCPRegistrationTicket) -> Bool {
        guard ticket.global == globalRevision,
              ticket.conversation == conversationRevisions[target.conversationIdentifier, default: 0],
              ticket.server == serverRevisions[target.serverIdentifier, default: 0],
              ticket.account == accountRevisions[.init(server: target.serverIdentifier, account: target.accountIdentifier), default: 0],
              target.configurationVersion.map({ $0 > (retiredCatalogVersions[target.serverIdentifier] ?? 0) }) ?? true else {
            fence.invalidate(); return false
        }
        knownTargets.insert(target)
        activeReplyFences[target, default: [:]][id] = fence
        return true
    }

    func unregister(_ target: MCPCallTarget, id: UUID) {
        activeReplyFences[target]?.removeValue(forKey: id)?.invalidate()
        if activeReplyFences[target]?.isEmpty == true { activeReplyFences.removeValue(forKey: target) }
    }

    func request(_ presentation: MCPApprovalPresentation) async -> AppMCPApprovalDecision {
        // Registration happens before authorization.prepare. If a config/account/conversation
        // fence advanced in between, invalidate() removed this target and the stale request must
        // never be republished to the UI.
        guard knownTargets.contains(presentation.request.target) else { return .cancelled }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .cancelled); return }
                let id = presentation.id
                let delay = max(0, presentation.request.expiresAt.timeIntervalSinceNow)
                let expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                    await self?.expire(id: id, token: token)
                }
                pending[id] = .init(token: token, presentation: presentation, continuation: continuation, expiry: expiry)
                publish()
            }
        } onCancel: { Task { await self.cancel(id: presentation.id, token: token) } }
    }

    func requestForm(_ presentation: MCPFormPresentation, handoffAuthority: MCPReplyAuthority? = nil,
                     completionWatch: MCPURLCompletionWatch? = nil) async -> AppMCPFormDecision {
        guard knownTargets.contains(presentation.target), pendingForms[presentation.id] == nil,
              pendingForms.count < Self.maximumPendingForms,
              (presentation.urlRequest == nil || handoffAuthority != nil),
              Date() < presentation.expiresAt else { return .invalidated }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .invalidated); return }
                let delay = max(0, presentation.expiresAt.timeIntervalSinceNow)
                let expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    await self?.finishForm(id: presentation.id, token: token, decision: .invalidated)
                }
                let invalidationWatch: Task<Void, Never>? = handoffAuthority.map { authority in
                    Task { [weak self] in
                        await authority.waitForInvalidation()
                        guard !Task.isCancelled else { return }
                        await self?.finishForm(id: presentation.id, token: token, decision: .invalidated)
                    }
                }
                let completionTask: Task<Void, Never>? = completionWatch.map { watch in
                    Task { [weak self] in
                        guard await watch.waitForCompletion(), !Task.isCancelled else { return }
                        await self?.reportURLCompletion(id: presentation.id, token: token)
                    }
                }
                pendingForms[presentation.id] = .init(token: token, presentation: presentation, continuation: continuation,
                                                      expiry: expiry, handoffAuthority: handoffAuthority, handoffFence: MCPReplyFence(),
                                                      invalidationWatch: invalidationWatch, completionWatch: completionTask)
                publishForms()
            }
        } onCancel: { Task { await self.finishForm(id: presentation.id, token: token, decision: .invalidated) } }
    }

    private func reportURLCompletion(id: UUID, token: UUID) {
        guard var pending = pendingForms[id], pending.token == token, pending.presentation.urlRequest != nil,
              knownTargets.contains(pending.presentation.target), Date() < pending.presentation.expiresAt else { return }
        pending.presentation.serverReportedCompletion = true
        pendingForms[id] = pending
        publishForms()
    }

    @discardableResult
    func resolveFormIfMatches(_ presentation: MCPFormPresentation, resolution: AppMCPFormResolution) -> Bool {
        guard let pending = pendingForms[presentation.id], pending.presentation == presentation,
              knownTargets.contains(presentation.target), Date() < presentation.expiresAt else { return false }
        let decision: AppMCPFormDecision
        switch resolution {
        case .decline: decision = .declined
        case .cancel: decision = .cancelled
        case .submit(let values):
            guard presentation.urlRequest == nil else { return false }
            guard let content = try? presentation.form.validate(values) else { return false }
            guard knownTargets.contains(presentation.target), Date() < presentation.expiresAt, !Task.isCancelled else { return false }
            decision = .accepted(content)
        case .continueURL:
            guard presentation.urlRequest != nil, presentation.urlOpened, !pending.openingURL else { return false }
            decision = .acceptedURL
        case .openURL: return false
        }
        finishForm(id: presentation.id, token: pending.token, decision: decision)
        return true
    }

    /// Claim one reviewed URL, then perform the actual browser handoff on the
    /// main actor while both the transport and this presentation remain live.
    func openURLIfMatches(_ presentation: MCPFormPresentation,
                          opener: @escaping @MainActor @Sendable (URL) -> Bool) async -> Bool {
        guard var pending = pendingForms[presentation.id], pending.presentation == presentation,
              let url = presentation.urlRequest?.url, let authority = pending.handoffAuthority,
              knownTargets.contains(presentation.target), Date() < presentation.expiresAt,
              !presentation.urlOpened, !pending.openingURL else { return false }
        pending.openingURL = true; pendingForms[presentation.id] = pending
        let token = pending.token, fence = pending.handoffFence, expiresAt = presentation.expiresAt
        let opened = await MainActor.run {
            (try? authority.adding(fence).commit {
                guard !Task.isCancelled, Date() < expiresAt else { return false }
                return opener(url)
            }) ?? false
        }
        guard var current = pendingForms[presentation.id], current.token == token else { return false }
        current.openingURL = false
        if opened { current.presentation.urlOpened = true }
        pendingForms[presentation.id] = current
        if opened { publishForms() }
        return opened
    }

    func handleElicitation(_ request: MCPServerRequest, target: MCPCallTarget, serverName: String,
                           accountName: String, argumentsSummary: String,
                           ticket: MCPRegistrationTicket, replyFence: MCPReplyFence) async throws -> MCPServerReply {
        guard request.method == "elicitation/create" else {
            return ticket.protect(.error(.init(code: -32601, message: "Unsupported server request."))).guarded(by: replyFence)
        }
        let form: MCPElicitationForm
        var urlRequest: MCPElicitationURL?
        let handoff: MCPReplyAuthority?
        do {
            if request.params?.objectValue?["mode"] == .string("url") {
                let value = try MCPElicitationURL(params: request.params, requiresElicitationID: false)
                guard let original = request.handoffAuthority else {
                    return ticket.protect(.error(.init(code: -32602, message: "URL interaction cannot be safely authorized."))).guarded(by: replyFence)
                }
                handoff = original.combining(ticket.authority).adding(replyFence)
                form = try MCPElicitationForm(params: .object(["message": .string("URL"),
                    "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])]))
                urlRequest = value
            } else {
                form = try MCPElicitationForm(params: request.params)
                handoff = nil
            }
        } catch {
            return ticket.protect(.error(.init(code: -32602, message: "Unsupported or invalid elicitation request."))).guarded(by: replyFence)
        }
        let presentation = MCPFormPresentation(id: UUID(), target: target, serverName: serverName,
            accountName: accountName, argumentsSummary: argumentsSummary, form: form,
            expiresAt: Date().addingTimeInterval(9 * 60), isLegacyStdioScopeInferred: request.scope == .inferredLegacyStdio,
            urlRequest: urlRequest, retriesOriginalRequest: request.retriesOriginalRequest)
        let reply: MCPServerReply
        switch await requestForm(presentation, handoffAuthority: handoff, completionWatch: request.completionWatch) {
        case .accepted(let content): reply = .result(.object(["action": .string("accept"), "content": content]))
        case .acceptedURL: reply = .result(.object(["action": .string("accept")]))
        case .declined: reply = .result(.object(["action": .string("decline")]))
        case .cancelled: reply = .result(.object(["action": .string("cancel")]))
        case .invalidated: throw MCPAuthorizationError.requestCancelled
        }
        return ticket.protect(reply).guarded(by: replyFence)
    }

    @discardableResult
    func resolveIfMatches(_ presentation: MCPApprovalPresentation, resolution: MCPApprovalResolution) -> Bool {
        guard let value = pending[presentation.id], value.presentation == presentation else { return false }
        finish(id: presentation.id, decision: .resolution(resolution))
        return true
    }

    func cancel(id: UUID) { finish(id: id, decision: .cancelled) }

    func cancel(conversationID: UUID) -> [MCPCallTarget] {
        conversationReplyFences.removeValue(forKey: conversationID.uuidString)?.invalidate()
        conversationRevisions[conversationID.uuidString, default: 0] &+= 1
        return invalidate { $0.conversationIdentifier == conversationID.uuidString }
    }

    func cancel(serverIdentifier: String, accountIdentifier: String? = nil) -> [MCPCallTarget] {
        if let accountIdentifier {
            let key = ServerAccount(server: serverIdentifier, account: accountIdentifier)
            accountReplyFences.removeValue(forKey: key)?.invalidate()
            accountRevisions[key, default: 0] &+= 1
        } else {
            serverReplyFences.removeValue(forKey: serverIdentifier)?.invalidate()
            serverRevisions[serverIdentifier, default: 0] &+= 1
        }
        return invalidate {
            $0.serverIdentifier == serverIdentifier
                && (accountIdentifier == nil || $0.accountIdentifier == accountIdentifier)
        }
    }

    func retireCatalog(serverIdentifier: String, through version: UInt64) {
        retiredCatalogVersions[serverIdentifier] = max(retiredCatalogVersions[serverIdentifier] ?? 0, version)
        _ = invalidate { $0.serverIdentifier == serverIdentifier && ($0.configurationVersion.map { $0 <= version } ?? false) }
    }

    func cancelAll() -> [MCPCallTarget] {
        globalReplyFence.invalidate(); globalReplyFence = MCPReplyFence()
        globalRevision &+= 1
        return invalidate { _ in true }
    }

    private func expire(id: UUID, token: UUID) {
        guard pending[id]?.token == token else { return }
        finish(id: id, decision: .expired)
    }

    private func cancel(id: UUID, token: UUID) {
        guard pending[id]?.token == token else { return }
        finish(id: id, decision: .cancelled)
    }

    private func finish(id: UUID, decision: AppMCPApprovalDecision) {
        guard let value = pending.removeValue(forKey: id) else { return }
        value.expiry.cancel()
        value.continuation.resume(returning: decision)
        publish()
    }

    private func finishForm(id: UUID, token: UUID, decision: AppMCPFormDecision) {
        guard let value = pendingForms[id], value.token == token else { return }
        pendingForms.removeValue(forKey: id)
        value.handoffFence.invalidate()
        value.expiry.cancel()
        value.invalidationWatch?.cancel()
        value.completionWatch?.cancel()
        value.continuation.resume(returning: decision)
        publishForms()
    }

    private func invalidate(_ predicate: (MCPCallTarget) -> Bool) -> [MCPCallTarget] {
        let targets = knownTargets.filter(predicate)
        for target in targets {
            if let fences = activeReplyFences.removeValue(forKey: target) {
                for fence in fences.values { fence.invalidate() }
            }
        }
        knownTargets.subtract(targets)
        let pendingIDs = pending.values.filter { predicate($0.presentation.request.target) }.map { $0.presentation.id }
        for id in pendingIDs { finish(id: id, decision: .cancelled) }
        let forms = pendingForms.values.filter { predicate($0.presentation.target) }.map { ($0.presentation.id, $0.token) }
        for (id, token) in forms { finishForm(id: id, token: token, decision: .invalidated) }
        return Array(targets)
    }

    private func publish() {
        approvalRevision &+= 1
        onChange(approvalRevision, pending.values.map(\.presentation).sorted { $0.request.createdAt < $1.request.createdAt })
    }
    private func publishForms() {
        formRevision &+= 1
        onFormsChange(formRevision, pendingForms.values.map(\.presentation).sorted { $0.expiresAt < $1.expiresAt })
    }
}

enum AppMCPDispatchError: LocalizedError, Equatable {
    case denied(String)
    case argumentsUnreviewable
    var errorDescription: String? {
        switch self {
        case .denied(let reason): reason
        case .argumentsUnreviewable: "MCP tool arguments are too large or complex to review."
        }
    }
}

struct AuthorizedMCPToolExecutor: ToolExecutor {
    let dispatcher: MCPAuthorizedDispatcher
    let authorization: MCPAuthorizationCoordinator
    let approvals: AppMCPApprovalBroker
    let tool: MCPToolDescriptor
    let accountIdentifier: String
    let serverName: String
    let accountName: String
    let policy: MCPDispatchPolicy
    let expectedConfigurationVersion: UInt64

    var descriptor: ToolDescriptor {
        let schema = (try? JSONEncoder().encode(tool.inputSchema)) ?? Data("{\"type\":\"object\"}".utf8)
        return .init(
            name: ToolName(rawValue: "mcp__\(tool.serverIdentifier)__\(tool.name)"),
            description: tool.description, inputSchema: schema, parallelSafe: false
        )
    }

    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        guard call.argumentsJSON.count <= MCPStdioTransport.maximumMessageBytes else { throw AppMCPDispatchError.argumentsUnreviewable }
        let arguments = try JSONDecoder().decode(MCPJSONValue.self, from: call.argumentsJSON)
        let argumentsReview = try MCPArgumentsSummary.fullReview(arguments)
        try Task.checkCancellation()
        try await dispatcher.requireConfigurationVersion(serverIdentifier: tool.serverIdentifier, expected: expectedConfigurationVersion)
        let ticket = await approvals.ticket(serverIdentifier: tool.serverIdentifier, accountIdentifier: accountIdentifier,
                                            conversationIdentifier: context.conversationID.uuidString)
        let target = await authorization.makeTarget(
            serverIdentifier: tool.serverIdentifier,
            accountIdentifier: accountIdentifier,
            conversationIdentifier: context.conversationID.uuidString,
            toolName: tool.name,
            arguments: arguments,
            configurationVersion: expectedConfigurationVersion
        )
        let replyFence = MCPReplyFence(), registration = UUID()
        guard await approvals.register(target, id: registration, fence: replyFence, ticket: ticket) else {
            throw MCPAuthorizationError.staleGeneration
        }
        defer { Task { await approvals.unregister(target, id: registration) } }
        let preparation = await authorization.prepare(
            target: target, descriptor: tool, policy: policy, autoReview: .ask
        )
        let receipt: MCPAuthorizationReceipt
        switch preparation {
        case .authorized(let value): receipt = value
        case .denied(let reason): throw AppMCPDispatchError.denied(reason)
        case .approvalRequired(let request):
            let presentation = MCPApprovalPresentation(
                request: request, serverName: serverName, accountName: accountName,
                argumentsSummary: argumentsReview, policy: policy
            )
            let decision = await approvals.request(presentation)
            switch decision {
            case .resolution(let resolution):
                guard let value = try await authorization.resolve(
                    requestID: request.id, resolution: resolution, policy: policy
                ) else { throw MCPAuthorizationError.denied }
                receipt = value
            case .expired:
                // Cancel first, then drain the core request. This cannot issue a receipt even if
                // the UI expiry timer fires slightly before the coordinator's wall clock boundary.
                try await Self.discardExpiredRequest(request.id, authorization: authorization, policy: policy)
                throw MCPAuthorizationError.requestExpired
            case .cancelled:
                await authorization.cancel(requestID: request.id)
                do {
                    _ = try await authorization.resolve(requestID: request.id, resolution: .allowOnce, policy: policy)
                } catch MCPAuthorizationError.unknownRequest {
                    throw MCPAuthorizationError.requestCancelled
                } catch MCPAuthorizationError.staleGeneration {
                    throw MCPAuthorizationError.requestCancelled
                }
                throw MCPAuthorizationError.requestCancelled
            }
        }
        let result: MCPToolResult
        do {
            result = try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt, policy: policy,
                                                    expectedConfigurationVersion: expectedConfigurationVersion,
                                                    authority: ticket.authority.adding(replyFence)) { request in
                try await approvals.handleElicitation(request, target: target, serverName: serverName, accountName: accountName,
                    argumentsSummary: argumentsReview, ticket: ticket, replyFence: replyFence)
            }
        } catch MCPError.remoteTaskOutcomeUnknown {
            throw ToolRemoteOutcomeUnknown()
        } catch MCPError.remoteToolTransportOutcomeUnknown {
            throw ToolRemoteOutcomeUnknown()
        } catch MCPError.remoteTaskProtocolOutcomeUnknown {
            throw ToolRemoteOutcomeUnknown()
        }
        let content: [ToolResultContent] = result.content.map { item in
            if let uri = item.uri { return .resource(uri: uri, mimeType: item.mimeType) }
            if let text = item.text { return .text(text) }
            if let data = item.data { return .text("[\(item.mimeType ?? item.type)] \(data)") }
            return .text("[\(item.type)]")
        }
        return .init(callID: call.id, content: content, isError: result.isError)
    }

    static func discardExpiredRequest(
        _ requestID: UUID,
        authorization: MCPAuthorizationCoordinator,
        policy: MCPDispatchPolicy
    ) async throws {
        await authorization.cancel(requestID: requestID)
        do {
            if try await authorization.resolve(
                requestID: requestID, resolution: .allowOnce, policy: policy
            ) != nil {
                throw MCPAuthorizationError.invalidReceipt
            }
        } catch let error as MCPAuthorizationError {
            switch error {
            case .requestCancelled, .requestExpired, .unknownRequest, .staleGeneration:
                return
            default:
                throw error
            }
        }
    }
}

actor MCPUserPolicyStore {
    private struct Document: Codable { var modes: [String: MCPPermissionMode] = [:] }
    private let url: URL
    private var document: Document

    init(url: URL) {
        self.url = url
        document = (try? JSONDecoder().decode(Document.self, from: Data(contentsOf: url))) ?? .init()
    }

    func mode(serverIdentifier: String) -> MCPPermissionMode { document.modes[serverIdentifier] ?? .ask }

    func set(_ mode: MCPPermissionMode, serverIdentifier: String) throws {
        document.modes[serverIdentifier] = mode
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(document).write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

struct MCPApprovalPanel: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    var conversationID: UUID? = nil

    var body: some View {
        let _ = uiLocale.identifier
        let approvals = model.pendingMCPApprovals.filter {
            $0.request.target.conversationIdentifier == (conversationID ?? model.selection)?.uuidString
        }
        let forms = model.pendingMCPForms.filter {
            $0.target.conversationIdentifier == (conversationID ?? model.selection)?.uuidString
        }
        if !approvals.isEmpty || !forms.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                if !approvals.isEmpty {
                    Label(localized("MCP tool approval"), systemImage: "checkmark.shield").font(.headline)
                }
                ForEach(approvals) { approval in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(approval.serverName) · \(approval.accountName)").fontWeight(.medium)
                            Spacer()
                            Text(approval.request.risk.risk.label(language: uiLocale.identifier)).foregroundStyle(approval.request.risk.risk.color)
                        }
                        Text(approval.request.target.toolName).font(.callout.monospaced())
                        if !approval.request.risk.reasons.isEmpty {
                            Text(approval.request.risk.reasons.map { FiliconLocalization.string($0, language: uiLocale.identifier) }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Text(localized("Review all arguments below. Values under sensitive keys are hidden."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            Text(verbatim: approval.argumentsSummary)
                                .font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxHeight: 180)
                        .accessibilityIdentifier("mcp-approval-arguments")
                        ViewThatFits(in: .horizontal) {
                            approvalButtons(approval, horizontal: true)
                            approvalButtons(approval, horizontal: false)
                        }
                        Text(localized("Expires \(approval.request.expiresAt.formatted(.dateTime.hour().minute().locale(uiLocale)))"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(10).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
                if !forms.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(forms) { form in
                                MCPFormCard(presentation: form) { model.resolveMCPForm(form, resolution: $0) }
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                }
            }
            .padding()
        }
    }

    private func approvalButtons(_ approval: MCPApprovalPresentation, horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        return layout {
            Button(localized("Allow Once")) { model.resolveMCPApproval(approval, resolution: .allowOnce) }
            Button(localized("Always Exact Arguments")) { model.resolveMCPApproval(approval, resolution: .allowAlways(scope: .exactArguments)) }
                .disabled(!approval.canPersist)
            Button(localized("Always This Tool")) { model.resolveMCPApproval(approval, resolution: .allowAlways(scope: .tool)) }
                .disabled(!approval.canPersistTool)
            Button(localized("Deny"), role: .destructive) { model.resolveMCPApproval(approval, resolution: .deny) }
        }
    }

    private func localized(_ value: LocalizedText) -> String {
        FiliconLocalization.render(value, language: uiLocale.identifier)
    }
}

extension MCPApprovalPresentation {
    var canPersist: Bool { policy.managedCeiling == .always && request.risk.risk != .unknown }
    var canPersistTool: Bool { canPersist }
}

private extension MCPToolRisk {
    func label(language: String) -> String {
        let key: String
        switch self {
        case .localRead: key = "Local read"
        case .openWorldRead: key = "Open-world read"
        case .mutation: key = "Mutation"
        case .destructive: key = "Destructive"
        case .unknown: key = "Unknown — fail closed"
        }
        return FiliconLocalization.string(key, language: language)
    }
    var color: Color {
        switch self {
        case .localRead: .secondary
        case .openWorldRead: .blue
        case .mutation: .orange
        case .destructive, .unknown: .red
        }
    }
}

enum MCPArgumentsSummary {
    /// Unlike the compact form context, approval must not silently omit
    /// arguments. Bound traversal and reject an unreviewable value instead.
    static func fullReview(_ value: MCPJSONValue) throws -> String {
        var nodes = 0
        func sanitized(_ value: MCPJSONValue, key: String?, depth: Int) throws -> MCPJSONValue {
            nodes += 1
            guard nodes <= 100_000, depth <= 64 else { throw AppMCPDispatchError.argumentsUnreviewable }
            if let key, isSensitive(key) { return .string("<redacted>") }
            switch value {
            case .array(let values):
                return .array(try values.map { try sanitized($0, key: nil, depth: depth + 1) })
            case .object(let values):
                var result: [String: MCPJSONValue] = [:]
                result.reserveCapacity(values.count)
                for (key, child) in values { result[key] = try sanitized(child, key: key, depth: depth + 1) }
                return .object(result)
            default: return value
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(sanitized(value, key: nil, depth: 0))
        guard data.count <= MCPStdioTransport.maximumMessageBytes,
              let text = String(data: data, encoding: .utf8) else { throw AppMCPDispatchError.argumentsUnreviewable }
        // Preserve the JSON value while preventing invisible directional
        // controls from visually reordering approval text or field names.
        var visible = ""
        visible.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069:
                visible += String(format: "\\u%04X", scalar.value)
            default: visible.unicodeScalars.append(scalar)
            }
        }
        guard visible.utf8.count <= MCPStdioTransport.maximumMessageBytes else { throw AppMCPDispatchError.argumentsUnreviewable }
        return visible
    }

    private static func isSensitive(_ key: String) -> Bool {
        ["token", "secret", "password", "authorization", "credential", "api_key", "apikey"].contains { key.lowercased().contains($0) }
    }

    static func make(_ value: MCPJSONValue) -> String {
        String(render(value, key: nil).prefix(2_000))
    }

    private static func render(_ value: MCPJSONValue, key: String?) -> String {
        if let key, isSensitive(key) {
            return "<redacted>"
        }
        return switch value {
        case .null: "null"
        case .bool(let value): value ? "true" : "false"
        case .number(let value): String(value)
        case .string(let value): "\"\(String(value.prefix(300)))\""
        case .array(let values): "[" + values.prefix(20).map { render($0, key: nil) }.joined(separator: ", ") + "]"
        case .object(let values):
            "{" + values.keys.sorted().prefix(30).map { "\($0): \(render(values[$0]!, key: $0))" }.joined(separator: ", ") + "}"
        }
    }
}
