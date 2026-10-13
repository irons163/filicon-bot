import FiliconAppServices
import Foundation

/// Pause only the requested settings reservation, after the real quota writer
/// has persisted it and before the real agent service's synchronous save.
final class AgentSettingsReservationBarrier: @unchecked Sendable {
    private struct Ledger: Decodable {
        let reservations: [UUID: StorageQuotaReservation]
    }
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let ledgerURL: URL
    private var key: String?
    private var entered = false
    private var expired = false
    init(root: URL) { ledgerURL = root.appending(path: "quota/storage-quota-v1.json") }
    var isWaiting: Bool { lock.withLock { entered } }
    var timedOut: Bool { lock.withLock { expired } }
    func arm(conversationID: UUID) { lock.withLock { key = "sidebar-local-\(conversationID)" } }
    func arm(agentID: UUID) { lock.withLock { key = "agent-\(agentID)" } }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let shouldWait = try lock.withLock {
            guard point == .afterReservationPersist, let key else { return false }
            let ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: ledgerURL))
            guard ledger.reservations.values.contains(where: { $0.record.scope == "workflow" && $0.record.key == key }) else { return false }
            self.key = nil; entered = true
            return true
        }
        if shouldWait, release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
    }
    func open() { release.signal() }
}
