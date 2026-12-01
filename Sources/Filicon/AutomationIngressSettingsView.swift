import AppKit
import SwiftUI
import FiliconAutomations

struct AutomationIngressSettingsView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var routeName = ""
    @State private var provider: AutomationIngressProvider = .generic
    @State private var secret = ""
    @State private var bindMode: AutomationIngressBindMode = .loopback
    @State private var port = "0"
    @State private var localNetworkOptIn = false
    @State private var endpoints: [UUID: URL] = [:]
    @State private var teamsTenantID = ""
    @State private var teamsClientID = ""
    @State private var teamsCallbackPort = "39871"
    @State private var teamsResumeAfterRestart = false

    init(initialProvider: AutomationIngressProvider = .generic) {
        _provider = State(initialValue: initialProvider)
    }

    var body: some View {
        let _ = uiLocale.identifier
        Section(l10n("Webhook ingress")) {
            HStack {
                Label(statusLabel, systemImage: statusSymbol)
                if let boundPort = model.automationIngressStatus.port {
                    Text(l10n("Port \(boundPort)")).foregroundStyle(.secondary)
                }
                Spacer()
                if model.automationIngressStatus.state == .running {
                    Button(l10n("Stop")) { Task { await model.stopAutomationIngress() } }
                } else {
                    Button(l10n("Start")) { Task { await start() } }
                }
            }
            if let error = model.automationIngressStatus.error, !error.isEmpty {
                Text(FiliconLocalization.message(error)).foregroundStyle(.red).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Bind"))
                Picker("", selection: $bindMode) {
                    Text(l10n("This Mac only")).tag(AutomationIngressBindMode.loopback)
                    Text(l10n("Local network")).tag(AutomationIngressBindMode.localNetwork)
                }.labelsHidden().accessibilityLabel(l10n("Bind"))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Port (0 chooses an available port)"))
                TextField("", text: $port).accessibilityLabel(l10n("Port (0 chooses an available port)"))
            }.padding(.horizontal, 8)
            if bindMode == .localNetwork {
                Toggle(l10n("I understand devices on my local network can reach these signed webhook endpoints"), isOn: $localNetworkOptIn)
                Text(l10n("Each request still needs the route-specific HMAC secret. Filicon never exposes webhook secrets in this screen or its audit log."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Provider"))
                Picker("", selection: $provider) {
                    ForEach(AutomationIngressProvider.allCases) { value in
                        Text(providerLabel(value)).tag(value)
                    }
                }.labelsHidden().accessibilityLabel(l10n("Provider"))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Route name"))
                TextField("", text: $routeName).accessibilityLabel(l10n("Route name"))
                Text(l10n("Signing secret"))
                SecureField("", text: $secret).accessibilityLabel(l10n("Signing secret"))
            }.padding(.horizontal, 8)
            Text(FiliconLocalization.string(provider.authenticationSemantics))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button(l10n("Add signed route")) {
                let values = (routeName, provider, secret)
                routeName = ""
                secret = ""
                Task {
                    await model.saveAutomationIngressRoute(name: values.0, provider: values.1, secret: values.2)
                    await refreshEndpoints()
                }
            }
            .disabled(routeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || secret.isEmpty)

            if provider == .microsoftTeams {
                Divider()
                Text(l10n("Teams signed-in user")).font(.headline)
                Text(l10n("Link your current Filicon account to your Microsoft work or school account. Only matching signed Teams messages can start restricted routines."))
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("Microsoft tenant ID"))
                    TextField("", text: $teamsTenantID).accessibilityLabel(l10n("Microsoft tenant ID"))
                    Text(l10n("Microsoft application client ID"))
                    TextField("", text: $teamsClientID).accessibilityLabel(l10n("Microsoft application client ID"))
                    Text(l10n("Registered callback port"))
                    TextField("", text: $teamsCallbackPort).accessibilityLabel(l10n("Registered callback port"))
                }.padding(.horizontal, 8)
                Text(l10n("Register this public-client redirect URI in the Microsoft application manifest using the same port."))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let port = UInt16(teamsCallbackPort.trimmingCharacters(in: .whitespacesAndNewlines)), port != 0 {
                    let redirect = "http://127.0.0.1:\(port)/oauth/callback"
                    HStack {
                        Text(redirect).font(.caption.monospaced()).textSelection(.enabled)
                        Button(l10n("Copy")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(redirect, forType: .string)
                        }
                    }
                }
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    if let identity = model.teamsIdentity, identity.expiresAt > context.date, model.hasCurrentTeamsIdentity {
                        HStack {
                            Text(l10n("Microsoft user ID"))
                            Text(identity.userID.uuidString.lowercased()).textSelection(.enabled)
                        }.font(.caption.monospaced())
                        HStack {
                            Text(l10n("Microsoft verification expires"))
                            Text(identity.expiresAt, style: .time)
                        }.font(.caption).foregroundStyle(.secondary)
                    } else if model.teamsIdentity != nil || model.teamsHasRecoverySession {
                        Text(l10n("The linked sign-in expired or is unavailable. Reconnect to resume restricted routines."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(l10n("Restore Microsoft sign-in after restart"),
                       isOn: model.teamsHasRecoverySession ? .constant(true) : $teamsResumeAfterRestart)
                    .disabled(model.teamsIdentityConnecting || model.teamsHasRecoverySession)
                Text(l10n("This option saves the short-lived Microsoft access token in Keychain. Restore requires the same Filicon sign-in and an unexpired token."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(l10n("Connect Microsoft account")) {
                        let (tenant, client, port) = (teamsTenantID, teamsClientID, teamsCallbackPort)
                        let resume = model.teamsHasRecoverySession || teamsResumeAfterRestart
                        Task { await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: port, resumeAfterRestart: resume) }
                    }
                    .disabled(!model.canConnectTeamsIdentity || model.teamsIdentityConnecting || teamsTenantID.isEmpty || teamsClientID.isEmpty)
                    if model.teamsIdentityConnecting {
                        ProgressView().controlSize(.small)
                        Button(l10n("Cancel")) { Task { await model.disconnectTeamsIdentity() } }
                    } else if model.teamsIdentity != nil || model.teamsHasRecoverySession {
                        Button(l10n("Disconnect")) { Task { await model.disconnectTeamsIdentity() } }
                    }
                }
                if !model.canConnectTeamsIdentity {
                    Text(l10n("Sign in to Filicon and enter a tenant ID, client ID, and registered callback port."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            ForEach(model.automationIngressRoutes) { route in
                let snapshot = model.automationIngressRouteSnapshots[route.id]
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(route.name)
                            Text(providerLabel(route.provider)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(l10n("Remove"), role: .destructive) {
                            Task {
                                guard let snapshot else { return }
                                await model.removeAutomationIngressRoute(snapshot)
                                await refreshEndpoints()
                            }
                        }
                    }
                    if let url = endpoints[route.id] {
                        HStack {
                            Text(url.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
                            Button(l10n("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                            }
                        }
                    } else {
                        Text(route.path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
            }

            if !model.automationIngressAudit.isEmpty {
                DisclosureGroup(l10n("Recent ingress audit")) {
                    ForEach(model.automationIngressAudit) { entry in
                        HStack(alignment: .top) {
                            Image(systemName: entry.disposition == .accepted ? "checkmark.shield" : "xmark.shield")
                                .foregroundStyle(entry.disposition == .accepted ? .green : .red)
                            VStack(alignment: .leading) {
                                Text(entry.reason).textSelection(.enabled)
                                HStack {
                                    Text(entry.provider.map(providerLabel) ?? l10n("Unknown route"))
                                    Text(entry.receivedAt, style: .relative)
                                    if let deliveryID = entry.deliveryID ?? entry.externalEventID {
                                        Text(deliveryID).textSelection(.enabled)
                                    }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .task {
            bindMode = model.automationIngressStatus.bindMode
            localNetworkOptIn = UserDefaults.standard.bool(forKey: "FiliconAutomationIngressLANOptIn")
            await refreshEndpoints()
        }
        .onChange(of: model.automationIngressStatus) { _, _ in Task { await refreshEndpoints() } }
    }

    private var statusLabel: String {
        switch model.automationIngressStatus.state {
        case .stopped: l10n("Stopped")
        case .starting: l10n("Starting")
        case .running: l10n("Listening")
        case .failed: l10n("Failed")
        }
    }

    private var statusSymbol: String {
        switch model.automationIngressStatus.state {
        case .running: "antenna.radiowaves.left.and.right"
        case .failed: "exclamationmark.triangle"
        case .starting: "hourglass"
        case .stopped: "stop.circle"
        }
    }

    private func start() async {
        guard let requestedPort = UInt16(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            model.errorMessage = l10n("Enter a port from 0 through 65535.")
            return
        }
        await model.startAutomationIngress(
            bindMode: bindMode,
            port: requestedPort,
            lanOptIn: bindMode == .localNetwork && localNetworkOptIn
        )
        await refreshEndpoints()
    }

    @MainActor
    private func refreshEndpoints() async {
        var values: [UUID: URL] = [:]
        for route in model.automationIngressRoutes {
            if let endpoint = await model.automationIngressEndpoint(routeID: route.id) {
                values[route.id] = endpoint
            }
        }
        endpoints = values
    }

    private func providerLabel(_ value: AutomationIngressProvider) -> String {
        switch value {
        case .generic: l10n("Generic HMAC")
        case .slack: l10n("Slack")
        case .github: l10n("GitHub")
        case .microsoftTeams: l10n("Microsoft Teams")
        case .linear: l10n("Linear")
        case .sentry: l10n("Sentry")
        case .pagerDuty: l10n("PagerDuty")
        }
    }
}
