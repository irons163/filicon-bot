import AppKit
import SwiftUI
import FiliconAutomations
import FiliconChannels

struct SlackDirectoryAccess: Sendable {
    let accountID: String
    let generation: UInt64
    let connections: [ChannelConnection]
    let lookup: @MainActor @Sendable (UUID) async throws -> [ChannelConversationInfo]
}

private struct SlackDirectoryAccessKey: EnvironmentKey {
    static let defaultValue: SlackDirectoryAccess? = nil
}
extension EnvironmentValues {
    var slackDirectoryAccess: SlackDirectoryAccess? {
        get { self[SlackDirectoryAccessKey.self] }
        set { self[SlackDirectoryAccessKey.self] = newValue }
    }
}

@MainActor final class SlackConversationLookup: ObservableObject {
    @Published private(set) var values: [ChannelConversationInfo] = []
    @Published private(set) var loading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var failure: String?
    private var task: Task<Void, Never>?
    private var requestID = UUID()
    private var accountID: String?
    private var generation: UInt64?
    private var connection: ChannelConnection?

    func clear() {
        task?.cancel(); task = nil; requestID = UUID()
        values = []; failure = nil; loading = false; hasLoaded = false
        accountID = nil; generation = nil; connection = nil
    }
    func load(access: SlackDirectoryAccess, connectionID: UUID) {
        clear()
        guard let selected = access.connections.first(where: { $0.id == connectionID }) else { return }
        let ticket = requestID
        accountID = access.accountID; generation = access.generation; connection = selected; loading = true
        task = Task { [weak self] in
            do {
                let values = try await access.lookup(connectionID)
                guard let self, !Task.isCancelled, requestID == ticket else { return }
                self.values = values; loading = false; hasLoaded = true; task = nil
            } catch {
                guard let self, requestID == ticket else { return }
                if !(error is CancellationError) { failure = error.localizedDescription }
                loading = false; task = nil
            }
        }
    }
    func matches(_ query: String) -> [ChannelConversationInfo] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        return values.filter { term.isEmpty || $0.name.localizedStandardContains(term) || $0.id.localizedStandardContains(term) }
    }
    func selectedID(_ value: ChannelConversationInfo, access: SlackDirectoryAccess) -> String? {
        guard !loading, accountID == access.accountID, generation == access.generation,
              let connection, access.connections.contains(connection), values.contains(value) else { return nil }
        return value.id
    }
}

struct SlackConversationNamePicker: View {
    @Environment(\.slackDirectoryAccess) private var access
    @Binding var conversationID: String
    @StateObject private var lookup = SlackConversationLookup()
    @State private var connectionID: UUID?
    @State private var query = ""
    var body: some View {
        if let access {
            VStack(alignment: .leading, spacing: 8) {
                if access.connections.isEmpty {
                    Text(l10n("Connect Slack in Channels to look up connected conversation names."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker(l10n("Slack connection"), selection: $connectionID) {
                        Text(l10n("Choose…")).tag(Optional<UUID>.none)
                        ForEach(access.connections) { Text(verbatim: $0.displayName).tag(Optional($0.id)) }
                    }
                    HStack {
                        TextField(l10n("Find a connected channel by name"), text: $query)
                        Button(l10n("Look up names")) {
                            if let connectionID { lookup.load(access: access, connectionID: connectionID) }
                        }.disabled(connectionID == nil || lookup.loading)
                        if lookup.loading { ProgressView().controlSize(.small) }
                    }
                    if !lookup.values.isEmpty { ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(lookup.matches(query)) { value in
                                Button {
                                    if let id = lookup.selectedID(value, access: access) { conversationID = id }
                                } label: {
                                    HStack {
                                        Text(verbatim: "#\(value.name)")
                                        Spacer()
                                        Text(verbatim: value.id).font(.system(.caption, design: .monospaced))
                                    }
                                }.buttonStyle(.borderless)
                                .accessibilityIdentifier("slack-conversation-\(value.id)")
                            }
                        }
                    }.frame(maxHeight: 140) }
                    if lookup.hasLoaded && lookup.matches(query).isEmpty {
                        Text(l10n("No connected conversation matches this name.")).font(.caption).foregroundStyle(.secondary)
                    }
                    if let failure = lookup.failure { Text(FiliconLocalization.string(failure)).font(.caption).foregroundStyle(.red) }
                    Text(l10n("Names are read from this connection's configured channels. Selecting a name fills the exact ID above; Save keeps the existing ID-based matching rules. No channel is joined and no user identity is inferred."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .onChange(of: connectionID) { _, _ in lookup.clear() }
            .onChange(of: access.accountID) { _, _ in lookup.clear(); connectionID = nil }
            .onChange(of: access.generation) { _, _ in lookup.clear(); connectionID = nil }
            .onChange(of: access.connections) { _, _ in lookup.clear(); connectionID = nil }
            .onDisappear { lookup.clear() }
        }
    }
}

struct GitHubCIVerificationFields: View {
    @Binding var enabled: Bool
    @Binding var repository: String
    @Binding var branch: String
    @Binding var token: String
    @Binding var requiredContexts: String
    @Binding var requiredAppChecks: String
    @Binding var pullRequest: String
    @Binding var automaticRequiredChecks: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Toggle(l10n("Verify reported GitHub CI checks together"), isOn: $enabled)
            if enabled {
                TextField(l10n("Repository (owner/repository)"), text: $repository)
                TextField(l10n("Exact CI branch"), text: $branch)
                HStack {
                    Text(l10n("Pull request number (optional)"))
                        .font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    TextField(l10n("Pull request number (optional)"), text: $pullRequest)
                        .labelsHidden().frame(maxWidth: 130)
                }
                if !pullRequest.isEmpty {
                    Text(l10n("For a pull request, the branch is its base branch. Only the current head commit of an open pull request in this repository is checked. Merge-commit checks, forks and mergeability are not evaluated. Pull requests read access is required."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                SecureField(l10n("GitHub read token"), text: $token)
                Toggle(l10n("Include branch protection and active rulesets"), isOn: $automaticRequiredChecks)
                if automaticRequiredChecks {
                    Text(l10n("Reads the target branch's required checks and active rulesets. Incomplete reads prevent a CI result. App-specific requirements need matching check runs; this does not determine mergeability. Repository Administration read permission may be required."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text(l10n("Required check names")).font(.caption.weight(.medium))
                TextField(l10n("Required check names, one per line (optional)"), text: $requiredContexts, axis: .vertical)
                    .lineLimit(2...5)
                Text(l10n("These names can match any app's check run or commit status. All reported checks still count."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(l10n("Required app checks")).font(.caption.weight(.medium))
                TextField(l10n("Required app checks: APP_ID:check name, one per line (optional)"), text: $requiredAppChecks, axis: .vertical)
                    .lineLimit(2...5)
                Text(l10n(automaticRequiredChecks
                    ? "App checks require the exact check-run name and numeric GitHub App ID. Commit statuses cannot satisfy these entries."
                    : "App checks require the exact check-run name and numeric GitHub App ID. Commit statuses cannot satisfy these entries. This does not read branch protection or determine whether a pull request can merge."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(l10n("For github.com only. Use a token with read access to Checks, Commit statuses and Contents for this repository. It is stored in Keychain separately from the webhook signing secret."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !automaticRequiredChecks { Text(l10n(pullRequest.isEmpty
                    ? "CI triggers after the branch head's reported checks and statuses have all finished. Pending, incomplete or failed reads emit no CI result. Later checks and reruns can produce a new result; this does not verify branch protection requirements."
                    : "PR head CI triggers after that commit's reported checks and statuses have all finished. Pending, incomplete or failed reads emit no CI result. Later checks and reruns can produce a new result; this does not verify branch protection requirements."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                Text(l10n("Pending CI is rechecked up to six times, about 10 seconds apart. After a restart, checks resume if the listener is restored within 10 minutes of the notification. Stopping the listener or changing the route cancels them."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AutomationIngressSettingsView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var routeName = ""
    @State private var provider: AutomationIngressProvider = .generic
    @State private var secret = ""
    @State private var verifyGitHubCI = false
    @State private var githubRepository = ""
    @State private var githubBranch = "main"
    @State private var githubToken = ""
    @State private var githubRequiredContexts = ""
    @State private var githubRequiredAppChecks = ""
    @State private var githubPullRequest = ""
    @State private var githubAutomaticRequiredChecks = false
    @State private var isSavingRoute = false
    @State private var bindMode: AutomationIngressBindMode = .loopback
    @State private var port = "0"
    @State private var localNetworkOptIn = false
    @State private var endpoints: [UUID: URL] = [:]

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
            Picker(l10n("Bind"), selection: $bindMode) {
                Text(l10n("This Mac only")).tag(AutomationIngressBindMode.loopback)
                Text(l10n("Local network")).tag(AutomationIngressBindMode.localNetwork)
            }
            TextField(l10n("Port (0 chooses an available port)"), text: $port)
            if bindMode == .localNetwork {
                Toggle(l10n("I understand devices on my local network can reach these signed webhook endpoints"), isOn: $localNetworkOptIn)
                Text(l10n("Each request still needs the route-specific HMAC secret. Filicon never exposes webhook secrets in this screen or its audit log."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()
            Picker(l10n("Provider"), selection: $provider) {
                ForEach(AutomationIngressProvider.allCases) { value in
                    Text(providerLabel(value)).tag(value)
                }
            }
            TextField(l10n("Route name"), text: $routeName)
            SecureField(l10n("Signing secret"), text: $secret)
            if provider == .github {
                GitHubCIVerificationFields(enabled: $verifyGitHubCI, repository: $githubRepository, branch: $githubBranch,
                    token: $githubToken, requiredContexts: $githubRequiredContexts, requiredAppChecks: $githubRequiredAppChecks,
                    pullRequest: $githubPullRequest, automaticRequiredChecks: $githubAutomaticRequiredChecks)
            }
            Text(FiliconLocalization.string(provider.authenticationSemantics))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button(l10n("Add signed route")) { addRoute() }
            .disabled(isSavingRoute || routeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || secret.isEmpty)

            ForEach(model.automationIngressRoutes) { route in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(route.name)
                            Text(providerLabel(route.provider)).font(.caption).foregroundStyle(.secondary)
                            if let configuration = route.githubCI {
                                Text(l10n("Verified CI: \(configuration.repository) · \(configuration.branch)"))
                                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                if configuration.automaticRequiredChecks == true {
                                    Text(l10n("Include branch protection and active rulesets"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let number = configuration.pullRequestNumber {
                                    Text(l10n("Pull request head: #\(number)"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if (try? configuration.validate()) == nil {
                                    Text(l10n("CI route configuration is invalid. Remove and add this route again."))
                                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                                }
                                if !configuration.requiredCheckNames.isEmpty {
                                    Text(l10n("Required check names"))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: configuration.requiredCheckNames.joined(separator: "\n"))
                                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                if !configuration.appChecks.isEmpty {
                                    Text(l10n("Required app checks"))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: configuration.appChecks.map { "\($0.appID):\($0.name)" }.joined(separator: "\n"))
                                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                        }
                        Spacer()
                        Button(l10n("Remove"), role: .destructive) {
                            Task {
                                await model.removeAutomationIngressRoute(id: route.id)
                                endpoints.removeValue(forKey: route.id)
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
                                    if let externalID = entry.externalEventID { Text(externalID).textSelection(.enabled) }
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
        .onChange(of: provider) { _, _ in verifyGitHubCI = false; githubToken = "" }
    }

    private func addRoute() {
        guard !isSavingRoute else { return }
        isSavingRoute = true
        let values = (routeName, provider, secret, verifyGitHubCI && provider == .github, githubRepository, githubBranch, githubToken, githubRequiredContexts, githubRequiredAppChecks, githubPullRequest, githubAutomaticRequiredChecks)
        let names = values.7.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task {
            let saved = await model.saveAutomationIngressRoute(name: values.0, provider: values.1, secret: values.2,
                githubRepository: values.3 ? values.4 : nil, githubBranch: values.3 ? values.5 : nil,
                githubToken: values.3 ? values.6 : nil, githubRequiredContexts: values.3 ? names : [],
                githubRequiredAppChecks: values.3 ? values.8 : "", githubPullRequest: values.3 ? values.9 : "",
                githubAutomaticRequiredChecks: values.3 && values.10)
            if saved, routeName == values.0, secret == values.2, githubToken == values.6, githubRequiredContexts == values.7, githubRequiredAppChecks == values.8, githubPullRequest == values.9, githubAutomaticRequiredChecks == values.10 {
                routeName = ""; secret = ""; githubToken = ""; githubRequiredContexts = ""; githubRequiredAppChecks = ""; githubPullRequest = ""; githubAutomaticRequiredChecks = false
            }
            isSavingRoute = false
            await refreshEndpoints()
        }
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
