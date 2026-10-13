import FiliconAgents
import FiliconAppServices
import Foundation

/// Hold quota completion only after the requested settings are truly on disk.
/// The agent service's original commit receipt must survive this actor hop.
final class SidebarSettingsCommitBarrier: @unchecked Sendable {
    private struct Saved: Decodable { let sidebarVisibility: [AgentSidebarVisibility] }
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let agentsURL: URL
    private var target: (UUID, Bool, Bool)?
    private var count = 0
    private var expired = false
    init(root: URL) { agentsURL = root.appending(path: "agents.json") }
    var isWaiting: Bool { lock.withLock { count == 1 } }
    var timedOut: Bool { lock.withLock { expired } }
    var injectedCount: Int { lock.withLock { count } }
    func arm(conversationID: UUID, hidden: Bool, fail: Bool) {
        lock.withLock { target = (conversationID, hidden, fail) }
    }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let failure: Bool? = try lock.withLock {
            guard point == .afterCommitPersist, let target else { return nil }
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: agentsURL))
            guard saved.sidebarVisibility.contains(where: { $0.conversationID == target.0 && $0.hidden == target.1 }) else { return nil }
            self.target = nil; count += 1
            return target.2
        }
        guard let failure else { return }
        if release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
        if failure { throw CocoaError(.fileWriteUnknown) }
    }
    func open() { release.signal() }
}
