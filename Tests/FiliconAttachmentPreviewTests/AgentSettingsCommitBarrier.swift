import FiliconAgents
import FiliconAppServices
import Foundation

/// Hold quota completion only after the requested settings are truly on disk.
/// The agent service's original commit receipt must survive this actor hop.
final class AgentSettingsCommitBarrier: @unchecked Sendable {
    private struct Saved: Decodable {
        struct Profile: Decodable { let id: UUID; let notifyOnAgentUpdates: Bool }
        let sidebarVisibility: [AgentSidebarVisibility]
        let agents: [Profile]
    }
    private enum Target { case visibility(UUID, Bool), notifications(UUID, Bool) }
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let agentsURL: URL
    private var target: (Target, Bool)?
    private var count = 0
    private var expired = false
    init(root: URL) { agentsURL = root.appending(path: "agents.json") }
    var isWaiting: Bool { lock.withLock { count == 1 } }
    var timedOut: Bool { lock.withLock { expired } }
    var injectedCount: Int { lock.withLock { count } }
    func arm(conversationID: UUID, hidden: Bool, fail: Bool) {
        lock.withLock { target = (.visibility(conversationID, hidden), fail) }
    }
    func arm(agentID: UUID, enabled: Bool, fail: Bool) {
        lock.withLock { target = (.notifications(agentID, enabled), fail) }
    }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let failure: Bool? = try lock.withLock {
            guard point == .afterCommitPersist, let target else { return nil }
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: agentsURL))
            let matches: Bool
            switch target.0 {
            case .visibility(let id, let hidden):
                matches = saved.sidebarVisibility.contains { $0.conversationID == id && $0.hidden == hidden }
            case .notifications(let id, let enabled):
                matches = saved.agents.contains { $0.id == id && $0.notifyOnAgentUpdates == enabled }
            }
            guard matches else { return nil }
            self.target = nil; count += 1
            return target.1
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
