import AppKit
import Foundation
import UserNotifications
import FiliconAppServices
import FiliconAgents

extension Notification.Name {
    static let filiconOpenDeepLink = Notification.Name("FiliconOpenDeepLink")
}

@MainActor
protocol FiliconApplicationActivating: AnyObject {
    @discardableResult func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool
    func activate(ignoringOtherApps flag: Bool)
}

extension NSApplication: FiliconApplicationActivating {}

@MainActor
final class FiliconApplicationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let application: any FiliconApplicationActivating

    override convenience init() { self.init(application: NSApplication.shared) }

    init(application: any FiliconApplicationActivating) {
        self.application = application
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Xcode's Swift-package Run and `swift run` launch an unbundled binary.
        // macOS defaults those to .prohibited, even when SwiftUI draws a window:
        // no Dock entry, app activation, or keyboard focus. Filicon is always a
        // foreground app, regardless of whether it has an enclosing .app bundle.
        application.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Do this once at launch, not on view updates (which would steal focus).
        // It must precede the unbundled-build notification guard below.
        application.activate(ignoringOtherApps: true)
        // `swift run Filicon` launches the executable without an enclosing
        // `.app` bundle. UserNotifications requires an app bundle proxy, so
        // keep the development executable usable while retaining notifications
        // for packaged macOS builds.
        guard Bundle.main.bundleURL.pathExtension.lowercased() == "app" else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let raw = response.notification.request.content.userInfo["deepLink"] as? String,
              let url = URL(string: raw),
              FiliconDeepLink(url: url) != nil else { return }
        await MainActor.run {
            NSApplication.shared.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(name: .filiconOpenDeepLink, object: url)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        guard notification.request.content.userInfo["filiconWorkflowAction"] as? Bool == true else { return [] }
        return [.banner, .list, .sound]
    }
}

enum WorkflowNotificationError: LocalizedError {
    case unavailable, permissionDenied
    var errorDescription: String? {
        switch self {
        case .unavailable: "Local notifications are unavailable for this account."
        case .permissionDenied: "Allow notifications in macOS settings before running this action."
        }
    }
}

private final class WorkflowNotificationWait<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var result: Result<Value, any Error>?

    func install(_ value: CheckedContinuation<Value, any Error>) -> Bool {
        let prior = lock.withLock { () -> Result<Value, any Error>? in
            if let result { return result }
            continuation = value
            return nil
        }
        if let prior { value.resume(with: prior); return false }
        return true
    }

    func finish(_ value: Result<Value, any Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Value, any Error>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: value)
    }
}

@MainActor
protocol WorkflowLocalNotificationBackend: AnyObject {
    var isAvailable: Bool { get }
    func authorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void)
    func submit(identifier: String, title: String, body: String, agentID: UUID?,
                completion: @escaping @Sendable (Error?) -> Void)
    func remove(identifier: String)
}

@MainActor
private final class SystemWorkflowNotificationBackend: WorkflowLocalNotificationBackend {
    var isAvailable: Bool { Bundle.main.bundleURL.pathExtension.lowercased() == "app" }
    func authorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in completion(settings.authorizationStatus) }
    }
    func submit(identifier: String, title: String, body: String, agentID: UUID?,
                completion: @escaping @Sendable (Error?) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        let link = agentID.map(FiliconDeepLink.agent) ?? .open
        content.userInfo = ["filiconWorkflowAction": true, "deepLink": link.url.absoluteString]
        UNUserNotificationCenter.current().add(.init(identifier: identifier, content: content, trigger: nil),
                                                withCompletionHandler: completion)
    }
    func remove(identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}

@MainActor
final class SystemNotificationService: ObservableObject {
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var unreadCount = 0
    private var throttle = NotificationThrottle(minimumInterval: 30)
    private var agentDecider = AgentNotificationDecider()
    private var dockBadgeProjector = DockBadgeProjector()
    private var agentBadgeCount = 0
    private var accountTransport = AccountNotificationTransport()
    private let workflowBackend: any WorkflowLocalNotificationBackend

    init(workflowBackend: (any WorkflowLocalNotificationBackend)? = nil) {
        self.workflowBackend = workflowBackend ?? SystemWorkflowNotificationBackend()
    }

    var notificationTransportIsActive: Bool { accountTransport.isActive }

    @discardableResult
    func activateNotificationTransport(scopeID: String) -> Bool {
        let transition = accountTransport.activate(scopeID: scopeID)
        guard transition != .unchanged else { return false }
        resetProjectedState()
        removeDeliveredNotifications()
        return true
    }

    @discardableResult
    func deactivateNotificationTransport() -> Bool {
        let transition = accountTransport.deactivate()
        guard transition != .unchanged else { return false }
        resetProjectedState()
        removeDeliveredNotifications()
        return true
    }

    func refreshAuthorization() async {
        guard Self.canUseUserNotifications else { return }
        authorizationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestAuthorization() async throws {
        guard Self.canUseUserNotifications else { return }
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        await refreshAuthorization()
    }

    func deliverCompletion(conversationID: UUID, title: String, preview: String) async {
        guard accountTransport.isActive else { return }
        guard !NSApplication.shared.isActive else { return }
        guard Self.canUseUserNotifications else { return }
        guard throttle.shouldDeliver(key: conversationID.uuidString) else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Filicon" : title
        content.body = String(preview.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        content.sound = .default
        content.userInfo = ["deepLink": FiliconDeepLink.conversation(conversationID).url.absoluteString]
        try? await UNUserNotificationCenter.current().add(.init(
            identifier: "conversation-\(conversationID.uuidString)-\(UUID().uuidString)",
            content: content,
            trigger: nil
        ))
        unreadCount += 1
        refreshDockBadge()
    }

    /// Submit the exact separately reviewed local notification while the
    /// account and workflow definition are fenced. The system's acceptance is
    /// reported; OS presentation still depends on the user's settings.
    func deliverWorkflowAction(_ plan: AgentWorkflowActionReviewPlan) async throws {
        guard case .notification(let title, let body) = plan.payload,
              workflowBackend.isAvailable, accountTransport.scopeID == plan.accountID else {
            throw WorkflowNotificationError.unavailable
        }
        let revision = accountTransport.revision
        let statusWait = WorkflowNotificationWait<UNAuthorizationStatus>()
        let authorization = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UNAuthorizationStatus, any Error>) in
                guard statusWait.install(continuation) else { return }
                workflowBackend.authorizationStatus { statusWait.finish(.success($0)) }
            }
        } onCancel: {
            statusWait.finish(.failure(CancellationError()))
        }
        guard authorization == .authorized || authorization == .provisional else {
            throw WorkflowNotificationError.permissionDenied
        }
        guard accountTransport.accepts(scopeID: plan.accountID, revision: revision) else { throw CancellationError() }
        let identifier = "workflow-\(plan.request.runID.uuidString)-\(plan.request.stepIndex)"
        let submission = WorkflowNotificationWait<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard submission.install(continuation) else { return }
                do {
                    try plan.commitFenced {
                        guard accountTransport.accepts(scopeID: plan.accountID, revision: revision) else { throw CancellationError() }
                        workflowBackend.submit(identifier: identifier, title: title, body: body, agentID: plan.request.agentID) { [weak self] error in
                            Task { @MainActor in
                                guard let self, self.accountTransport.accepts(scopeID: plan.accountID, revision: revision),
                                      (try? plan.commitFenced {}) != nil else {
                                    self?.workflowBackend.remove(identifier: identifier)
                                    submission.finish(.failure(CancellationError()))
                                    return
                                }
                                if let error { submission.finish(.failure(error)) }
                                else { submission.finish(.success(())) }
                            }
                        }
                    }
                } catch { submission.finish(.failure(error)) }
            }
        } onCancel: {
            submission.finish(.failure(CancellationError()))
            Task { @MainActor [weak self] in self?.workflowBackend.remove(identifier: identifier) }
        }
    }

    func seedAgentNotificationBaseline(_ snapshots: [AgentNotificationSnapshot]) {
        guard accountTransport.isActive else { return }
        agentDecider.seedBaseline(snapshots)
    }

    func handleAgentRoster(_ snapshots: [AgentNotificationSnapshot]) async {
        guard accountTransport.isActive else { return }
        let transitions = agentDecider.decide(
            agents: snapshots,
            isWindowFocused: NSApplication.shared.isActive
        )
        await deliverAgentTransitions(transitions)
    }

    func handleAgentSnapshot(_ snapshot: AgentNotificationSnapshot) async {
        guard accountTransport.isActive else { return }
        let transitions = agentDecider.decide(
            agent: snapshot,
            isWindowFocused: NSApplication.shared.isActive
        )
        await deliverAgentTransitions(transitions)
    }

    func updateAgentDockBadge(_ snapshots: [DockBadgeAgentSnapshot]) {
        guard accountTransport.isActive else {
            agentBadgeCount = 0
            refreshDockBadge()
            return
        }
        agentBadgeCount = dockBadgeProjector.apply(roster: snapshots)
        refreshDockBadge()
    }

    func forgetAgent(_ id: UUID) {
        let agentID = id.uuidString.lowercased()
        agentDecider.forget(agentID: agentID)
        agentBadgeCount = dockBadgeProjector.forget(id: agentID)
        refreshDockBadge()
    }

    func resetAgentState() {
        resetProjectedState()
    }

    func markAllViewed() {
        unreadCount = 0
        throttle.reset()
        refreshDockBadge()
    }

    private func deliverAgentTransitions(_ transitions: [AgentNotificationTransition]) async {
        guard accountTransport.isActive else { return }
        guard !transitions.isEmpty else { return }
        guard Self.canUseUserNotifications else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
        for transition in transitions {
            guard let id = UUID(uuidString: transition.agentID) else { continue }
            let value = transition.content
            let content = UNMutableNotificationContent()
            content.title = value.title
            content.body = value.body
            content.userInfo = ["deepLink": FiliconDeepLink.agent(id).url.absoluteString]
            if transition.kind == .needsInput {
                content.sound = .default
                content.interruptionLevel = .timeSensitive
            }
            try? await UNUserNotificationCenter.current().add(.init(
                identifier: "agent-\(transition.agentID)-\(transition.kind.rawValue)-\(UUID().uuidString)",
                content: content,
                trigger: nil
            ))
        }
    }

    private func refreshDockBadge() {
        let total = unreadCount + agentBadgeCount
        NSApplication.shared.dockTile.badgeLabel = total == 0 ? nil : String(total)
    }

    private func resetProjectedState() {
        agentDecider.reset()
        agentBadgeCount = dockBadgeProjector.reset()
        unreadCount = 0
        throttle.reset()
        refreshDockBadge()
    }

    private func removeDeliveredNotifications() {
        guard Self.canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    private static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }
}
