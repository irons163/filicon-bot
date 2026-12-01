import Foundation
import CryptoKit
import Darwin
import FiliconAgents
import FiliconDomain

public enum WorkflowDirectSessionError: String, LocalizedError, Sendable {
    case unavailable = "The workflow agent session is unavailable."
    case reviewRequired = "Review the workflow session again after changing its steps, references, account, conversation, agent or model."
    case busy = "The workflow conversation is working or awaiting a reply. This step was not started or retried."
    case anotherAccount = "The workflow session belongs to another account. Revoke it in that account before reviewing a new session."
    public var errorDescription: String? { rawValue }
}

/// Host-only human consent, separate from imported/model-authored workflow
/// definitions. Review covers the entire recipe and its resolved references.
public struct WorkflowDirectSessionBinding: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let workflowID: String
    public let agentID: UUID
    public let accountID: String
    public let conversationID: UUID
    public let conversationTitle: String
    public let definitionDigest: String
    public let identityDigest: String
    public let memoryAccess: AutomationGroupSessionBinding.MemoryAccess
    public let reviewedAt: Date

    public init(id: UUID = UUID(), workflow: AgentWorkflow, references: [AgentWorkflow], accountID: String,
                conversation: Conversation, profile: AgentProfile,
                memoryAccess: AutomationGroupSessionBinding.MemoryAccess = .none, reviewedAt: Date = Date()) throws {
        guard !accountID.isEmpty, accountID.utf8.count <= 1_024, workflow.agentID == profile.id,
              profile.archivedAt == nil, conversation.title.utf8.count <= 8_192,
              conversation.agentBinding == .init(accountID: accountID, agentID: profile.id),
              conversation.providerID == profile.providerID, conversation.modelID == profile.modelID else {
            throw WorkflowDirectSessionError.unavailable
        }
        self.id = id; workflowID = workflow.id; agentID = profile.id; self.accountID = accountID
        conversationID = conversation.id; conversationTitle = conversation.title
        definitionDigest = try Self.definitionDigest(workflow, references)
        identityDigest = try Self.identityDigest(conversation, profile)
        self.memoryAccess = memoryAccess; self.reviewedAt = reviewedAt
    }

    public func matches(workflow: AgentWorkflow, references: [AgentWorkflow], accountID: String,
                        conversation: Conversation, profile: AgentProfile) -> Bool {
        workflowID == workflow.id && agentID == workflow.agentID
            && matchesIdentity(accountID: accountID, conversation: conversation, profile: profile)
            && definitionDigest == (try? Self.definitionDigest(workflow, references))
    }

    public func matchesIdentity(accountID: String, conversation: Conversation, profile: AgentProfile) -> Bool {
        self.accountID == accountID && conversationID == conversation.id && profile.id == agentID && profile.archivedAt == nil
            && conversation.agentBinding == .init(accountID: accountID, agentID: agentID)
            && conversation.providerID == profile.providerID && conversation.modelID == profile.modelID
            && identityDigest == (try? Self.identityDigest(conversation, profile))
    }

    private static func definitionDigest(_ workflow: AgentWorkflow, _ references: [AgentWorkflow]) throws -> String {
        struct Definition: Encodable {
            let id: String; let agentID: UUID?; let name: String; let description: String
            let enabled: Bool; let trigger: AgentWorkflowTrigger; let steps: [AgentWorkflowStep]; let source: String?
            init(_ value: AgentWorkflow) throws {
                let value = try value.validated()
                id = value.id; agentID = value.agentID; name = value.name; description = value.description
                enabled = value.isEnabled; trigger = value.trigger; steps = value.steps; source = value.sourceReference
            }
        }
        guard references.count <= AgentWorkflowLimits.maximumReferences,
              Set(references.map(\.id)).count == references.count else { throw WorkflowDirectSessionError.unavailable }
        return try digest([Definition(workflow)] + references.map { try Definition($0) })
    }

    private static func identityDigest(_ conversation: Conversation, _ profile: AgentProfile) throws -> String {
        struct Identity: Encodable {
            let provider: ProviderID; let model: ModelID; let reasoning: ReasoningEffort
            let name: String; let title: String; let summary: String; let instructions: String
        }
        return try digest(Identity(provider: conversation.providerID, model: conversation.modelID,
            reasoning: conversation.reasoningEffort, name: profile.name, title: profile.title,
            summary: profile.summary, instructions: profile.instructions))
    }
    private static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
}

private struct WorkflowSessionBindingDocument: Decodable {
    let version: Int
    var bindings: [WorkflowDirectSessionBinding]
    var revisions: [String: UUID]
}

private struct WorkflowSessionRevisionMetadata: Codable {
    let bindingDigest: Data
    let revisions: [String: UUID]
}

public actor WorkflowDirectSessionBindingStore {
    private static let revisionAttribute = "com.filicon.workflow-session-revisions.v1"
    private static let maximumBytes = 1_000_000
    private let url: URL

    public init(url: URL) throws {
        self.url = url
        try Self.withStoreLock(url) {
            let stored = try Self.readDocument(url)
            if stored.needsMigration { try Self.persist(stored.document, at: url) }
        }
    }
    public func list() throws -> [WorkflowDirectSessionBinding] { try Self.withStoreLock(url) { try Self.read(url) } }
    public func binding(workflowID: String) throws -> WorkflowDirectSessionBinding? {
        try Self.withStoreLock(url) { try Self.read(url).first { $0.workflowID == workflowID } }
    }
    public func save(_ value: WorkflowDirectSessionBinding, replacing expected: WorkflowDirectSessionBinding?,
                     lease: AgentWorkflowExecutionScope.Lease) throws {
        try lease.commit {
            try Self.withStoreLock(url) {
                guard expected == nil || expected?.accountID == value.accountID else { throw WorkflowDirectSessionError.anotherAccount }
                var document = try Self.readDocument(url).document
                guard document.bindings.first(where: { $0.workflowID == value.workflowID }) == expected else {
                    throw WorkflowDirectSessionError.reviewRequired
                }
                document.bindings = document.bindings.filter { $0.workflowID != value.workflowID } + [value]
                document.revisions[value.workflowID] = UUID()
                try Self.persist(document, at: url)
            }
        }
    }
    public func revoke(_ expected: WorkflowDirectSessionBinding, lease: AgentWorkflowExecutionScope.Lease) throws {
        try lease.commit {
            try Self.withStoreLock(url) {
                var document = try Self.readDocument(url).document
                guard document.bindings.first(where: { $0.workflowID == expected.workflowID }) == expected else {
                    throw WorkflowDirectSessionError.reviewRequired
                }
                document.bindings.removeAll { $0.workflowID == expected.workflowID }
                document.revisions.removeValue(forKey: expected.workflowID)
                try Self.persist(document, at: url)
            }
        }
    }

    /// Captures the exact current binding and durable per-workflow revision.
    /// Missing/legacy revisions are written while the caller's lease is held.
    public func captureRecoveryIdentity(workflowID: String, expected: WorkflowDirectSessionBinding?,
                                        lease: AgentWorkflowExecutionScope.Lease) throws -> WorkflowSessionRecoveryIdentity {
        guard AgentWorkflow.isSafeIdentifier(workflowID), expected == nil || expected?.workflowID == workflowID else {
            throw WorkflowDirectSessionError.unavailable
        }
        return try lease.commit {
            try Self.withStoreLock(url) {
                let stored = try Self.readDocument(url)
                var document = stored.document
                guard document.bindings.first(where: { $0.workflowID == workflowID }) == expected else {
                    throw WorkflowDirectSessionError.reviewRequired
                }
                if stored.needsMigration || document.revisions[workflowID] == nil {
                    document.revisions[workflowID] = document.revisions[workflowID] ?? UUID()
                    try Self.persist(document, at: url)
                }
                guard let revision = document.revisions[workflowID] else { throw WorkflowDirectSessionError.unavailable }
                return .init(workflowID: workflowID, bindingID: expected?.id, revision: revision)
            }
        }
    }

    /// The operation is synchronous and runs with the binding store locked;
    /// callers must also hold account, source, definition and persona fences.
    public nonisolated func commitRecoveryIdentities(_ identities: [WorkflowSessionRecoveryIdentity],
                                                      operation: () throws -> Void) throws {
        guard !identities.isEmpty else { return try operation() }
        try Self.withStoreLock(url) {
            let document = try Self.readDocument(url).document
            let bindings = Dictionary(uniqueKeysWithValues: document.bindings.map { ($0.workflowID, $0.id) })
            guard identities.allSatisfy({ identity in
                identity.isSupported && AgentWorkflow.isSafeIdentifier(identity.workflowID)
                    && document.revisions[identity.workflowID] == identity.revision
                    && bindings[identity.workflowID] == identity.bindingID
            }) else { throw WorkflowDirectSessionError.reviewRequired }
            try operation()
        }
    }

    /// All process instances serialize the read/compare/write as one unit.
    /// The lock is opened relative to the validated directory without following
    /// a symlink and never unlinked while another process might hold it.
    private static func withStoreLock<T>(_ url: URL, _ operation: () throws -> T) throws -> T {
        try checkPath(url)
        let parent = url.deletingLastPathComponent().standardizedFileURL
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try checkPath(url)
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let descriptor = openat(directory, ".\(url.lastPathComponent).lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), fchmod(descriptor, mode_t(0o600)) == 0 else { throw WorkflowDirectSessionError.unavailable }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw WorkflowDirectSessionError.busy }
            usleep(10_000)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        try Task.checkCancellation()
        return try operation()
    }

    private static func checkPath(_ url: URL) throws {
        guard url.isFileURL else { throw WorkflowDirectSessionError.unavailable }
        var component = url.standardizedFileURL
        while component.path != "/" {
            if FileManager.default.fileExists(atPath: component.path) {
                let info = try component.resourceValues(forKeys: [.isSymbolicLinkKey])
                guard info.isSymbolicLink != true || ["/tmp", "/var", "/etc"].contains(component.path) else {
                    throw WorkflowDirectSessionError.unavailable
                }
            }
            component.deleteLastPathComponent()
        }
    }
    private static func read(_ url: URL) throws -> [WorkflowDirectSessionBinding] {
        try readDocument(url).document.bindings
    }

    private static func readDocument(_ url: URL) throws -> (document: WorkflowSessionBindingDocument, needsMigration: Bool) {
        try checkPath(url)
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT { return (.init(version: 2, bindings: [], revisions: [:]), false) }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size >= 0, info.st_size <= maximumBytes,
              let data = try file.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else {
            throw WorkflowDirectSessionError.unavailable
        }
        let decoder = JSONDecoder()
        if try JSONSerialization.jsonObject(with: data) is [Any] {
            let bindings = try decoder.decode([WorkflowDirectSessionBinding].self, from: data)
            try validate(bindings)
            let revisions = try readRevisions(descriptor, bindingBytes: data)
            return (.init(version: 2, bindings: bindings, revisions: revisions), false)
        }
        let document = try decoder.decode(WorkflowSessionBindingDocument.self, from: data)
        guard document.version == 2, validRevisions(document.revisions),
              document.bindings.allSatisfy({ document.revisions[$0.workflowID] != nil }) else {
            throw WorkflowDirectSessionError.unavailable
        }
        try validate(document.bindings)
        return (document, true)
    }

    private static func readRevisions(_ descriptor: Int32, bindingBytes: Data) throws -> [String: UUID] {
        let size = fgetxattr(descriptor, revisionAttribute, nil, 0, 0, 0)
        if size < 0, errno == ENOATTR { return [:] }
        guard size >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard size <= maximumBytes else { throw WorkflowDirectSessionError.unavailable }
        var bytes = Data(count: size)
        let read = bytes.withUnsafeMutableBytes {
            fgetxattr(descriptor, revisionAttribute, $0.baseAddress, size, 0, 0)
        }
        if read < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard read == size else { throw WorkflowDirectSessionError.unavailable }
        let metadata = try JSONDecoder().decode(WorkflowSessionRevisionMetadata.self, from: bytes)
        guard validRevisions(metadata.revisions) else { throw WorkflowDirectSessionError.unavailable }
        // Legacy writers replace the file without the attribute. An in-place
        // change to the binding bytes also invalidates the attached revisions.
        guard metadata.bindingDigest == Data(SHA256.hash(data: bindingBytes)) else { return [:] }
        return metadata.revisions
    }

    private static func validRevisions(_ revisions: [String: UUID]) -> Bool {
        revisions.count <= 10_000 && revisions.keys.allSatisfy(AgentWorkflow.isSafeIdentifier)
    }
    private static func validate(_ values: [WorkflowDirectSessionBinding]) throws {
        guard values.count <= AgentWorkflowLimits.maximumWorkflows,
              Set(values.map(\.workflowID)).count == values.count,
              values.allSatisfy({ AgentWorkflow.isSafeIdentifier($0.workflowID)
                  && !$0.accountID.isEmpty && $0.accountID.utf8.count <= 1_024 && $0.conversationTitle.utf8.count <= 8_192
                  && $0.definitionDigest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
                  && $0.identityDigest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil }) else {
            throw WorkflowDirectSessionError.unavailable
        }
    }
    private static func persist(_ document: WorkflowSessionBindingDocument, at url: URL) throws {
        try checkPath(url)
        try validate(document.bindings)
        guard validRevisions(document.revisions) else { throw WorkflowDirectSessionError.unavailable }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(document.bindings)
        let metadata = try encoder.encode(WorkflowSessionRevisionMetadata(
            bindingDigest: Data(SHA256.hash(data: bytes)), revisions: document.revisions
        ))
        guard bytes.count <= maximumBytes, metadata.count <= maximumBytes else { throw WorkflowDirectSessionError.unavailable }
        let temporary = url.deletingLastPathComponent().appending(path: ".workflow-consent-\(UUID()).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try file.write(contentsOf: bytes)
        // The old reader still sees its original JSON array. The new file and
        // its revisions become visible together through the existing rename.
        let result = metadata.withUnsafeBytes {
            fsetxattr(descriptor, revisionAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
        guard result == 0, fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
