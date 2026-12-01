import SwiftUI
import FiliconDomain
import FiliconAgents
import FiliconChannels
import FiliconAutomations
import FiliconMCP
import FiliconVoice
import FiliconSettings
import FiliconComputer
import FiliconPlugins
import FiliconProviderKit
import FiliconUpdater
import UniformTypeIdentifiers
import FiliconAccount
import FiliconRichContent
import FiliconSecurityKey

@main
struct FiliconApp: App {
    @NSApplicationDelegateAdaptor(FiliconApplicationDelegate.self) private var applicationDelegate
    @StateObject private var launch = FiliconLaunchState()
    @AppStorage(FiliconLocalization.preferenceKey) private var preferredLanguage = AppLanguage.system.rawValue

    var body: some Scene {
        WindowGroup(id: "main") {
            if let model = launch.model {
                ContentView()
                    .environmentObject(model)
                    .frame(minWidth: 512, minHeight: 520)
                    .preferredColorScheme(model.settings.theme.colorScheme)
                    .environment(\.locale, selectedLanguage.locale)
                    .background(AppWindowAccessor().frame(width: 0, height: 0))
                    .onOpenURL(perform: model.handleDeepLink)
                    .onReceive(NotificationCenter.default.publisher(for: .filiconOpenDeepLink)) { notification in
                        if let url = notification.object as? URL { model.handleDeepLink(url) }
                    }
            } else {
                StartupStorageFailureView(detail: launch.failure ?? "")
                    .environment(\.locale, selectedLanguage.locale)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            AboutCommands()
            CommandGroup(after: .newItem) {
                if let model = launch.model {
                    Button(FiliconLocalization.string("New Conversation")) { model.addConversation() }
                        .keyboardShortcut("n")
                        .disabled(!model.isBootstrapped)
                }
            }
            CommandMenu(FiliconLocalization.string("Conversation")) {
                if let model = launch.model {
                    Button(FiliconLocalization.string("Find in Chat")) {
                        NotificationCenter.default.post(name: .filiconFindInChat, object: model.selection)
                    }
                    .keyboardShortcut("f")
                    .disabled(model.selectedConversation == nil)
                }
            }
            CommandMenu(FiliconLocalization.string("Navigate")) {
                if let model = launch.model {
                    Button(FiliconLocalization.string("Search")) { model.focusGlobalSearch() }
                        .keyboardShortcut("k", modifiers: [.command])
                    Divider()
                    Button(FiliconLocalization.string("Back")) { model.goBack() }
                        .keyboardShortcut("[", modifiers: [.command])
                        .disabled(!model.canGoBack)
                    Button(FiliconLocalization.string("Forward")) { model.goForward() }
                        .keyboardShortcut("]", modifiers: [.command])
                        .disabled(!model.canGoForward)
                    Divider()
                    Button(FiliconLocalization.string("Reload Workspace")) { Task { await model.reloadRootWorkspace() } }
                        .keyboardShortcut("r", modifiers: [.command])
                }
            }
        }
        Settings {
            if let model = launch.model {
                SettingsView()
                    .environmentObject(model)
                    .preferredColorScheme(model.settings.theme.colorScheme)
                    .environment(\.locale, selectedLanguage.locale)
                    .frame(width: 660, height: 700)
            } else {
                StartupStorageFailureView(detail: launch.failure ?? "")
                    .environment(\.locale, selectedLanguage.locale)
            }
        }
        Window(l10n("About Filicon"), id: "about") {
            if let model = launch.model {
                AboutView()
                    .environmentObject(model)
                    .preferredColorScheme(model.settings.theme.colorScheme)
                    .environment(\.locale, selectedLanguage.locale)
            }
        }
        .windowResizability(.contentSize)
    }

    private var selectedLanguage: AppLanguage {
        AppLanguage(rawValue: preferredLanguage) ?? .system
    }
}

/// Do not construct any stores if startup cannot safely use the app's own root.
@MainActor
final class FiliconLaunchState: ObservableObject {
    let model: AppModel?
    let failure: String?

    init(context: () throws -> AppStartupContext = { try AppStartupContext.production() }) {
        do {
            model = AppModel(startupContext: try context())
            failure = nil
        } catch {
            model = nil
            failure = error.localizedDescription
        }
    }
}

private struct StartupStorageFailureView: View {
    @Environment(\.locale) private var locale
    let detail: String

    var body: some View {
        let _ = locale.identifier
        VStack(spacing: 16) {
            Image(systemName: "externaldrive.badge.exclamationmark").font(.system(size: 36))
            Text(l10n("Filicon could not open its data folder.")).font(.title2)
            Text(l10n("No workspace data was opened or moved. Check folder permissions, then restart Filicon."))
                .multilineTextAlignment(.center)
            Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button(l10n("Quit Filicon")) { NSApplication.shared.terminate(nil) }
        }
        .padding(32).frame(width: 520, height: 320)
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case traditionalChinese = "zh-Hant"
    case simplifiedChinese = "zh-Hans"
    case french = "fr"
    case spanish = "es"
    case japanese = "ja"
    case korean = "ko"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        LocalizedStringKey(localizationKey)
    }

    var localizationKey: String {
        switch self {
        case .system: "Follow System"
        case .english: "English"
        case .traditionalChinese: "Traditional Chinese"
        case .simplifiedChinese: "Simplified Chinese"
        case .french: "French"
        case .spanish: "Spanish"
        case .japanese: "Japanese"
        case .korean: "Korean"
        }
    }

    var locale: Locale {
        guard self == .system else { return Locale(identifier: rawValue) }
        return Self.systemLocale(preferredLanguages: Locale.preferredLanguages)
    }

    static func systemLocale(preferredLanguages: [String]) -> Locale {
        let preferred = (preferredLanguages.first ?? "en").replacingOccurrences(of: "_", with: "-").lowercased()
        if preferred.hasPrefix("zh-hant") || (!preferred.hasPrefix("zh-hans") && ["zh-tw", "zh-hk", "zh-mo"].contains(where: preferred.hasPrefix)) {
            return Locale(identifier: "zh-Hant")
        }
        if preferred.hasPrefix("zh") { return Locale(identifier: "zh-Hans") }
        let language = preferred.split(separator: "-").first.map(String.init) ?? "en"
        return Locale(identifier: ["en", "fr", "es", "ja", "ko"].contains(language) ? language : "en")
    }
}

struct ContentView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        let _ = uiLocale.identifier
        VStack(spacing: 0) {
            FiliconWorkspaceShell {
                workspaceDetail
            }
            AccountConnectionBanner()
            PersistenceRecoveryBanner()
            UpdateStatusPill()
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(FiliconTheme.canvas)
        .tint(FiliconTheme.accent)
        .alert(l10n("Filicon"), isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) { Button(l10n("OK")) { model.errorMessage = nil } } message: { Text(FiliconLocalization.message(model.errorMessage ?? "")) }
        .sheet(item: Binding(
            get: { model.pendingToolApprovals.first },
            set: { _ in }
        )) { request in
            LocalToolApprovalView(request: request)
                .environmentObject(model)
                .interactiveDismissDisabled()
        }
        .background(AttachmentPreviewWindowPresenter(item: model.attachmentPreview,
            onClose: model.dismissAttachmentPreview(id:)))
        .sheet(isPresented: $model.showingFeedback) { FeedbackView().environmentObject(model) }
        .sheet(isPresented: $model.showingOnboarding) { OnboardingView().environmentObject(model) }
        .overlay(alignment: .topTrailing) {
            InAppNotificationStack(
                trays: model.notificationTrays,
                onClear: { Task { await model.clearNotifications() } },
                onDismiss: { id in Task { await model.dismissNotification(id: id) } },
                onAction: { action in await model.performNotificationAction(action) }
            )
            .padding(16)
        }
        .background(SecurityKeyConsentHost(presenter: model.securityKeyConsentPresenter))
        .overlay { AccountAccessCover() }
        .overlay {
            if model.isUpdateRequired { RequiredUpdateOverlay() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.systemNotifications.markAllViewed() }
            conversationVisibilityChanged()
            Task {
                if phase == .active { await model.retryWorkspaceNavigationIfNeeded() }
                await model.setAutomationRuntimeActive(phase == .active)
                model.setWorkflowRuntimeActive(phase == .active)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            Task { await model.shutdownComputerIntegration() }
        }
        .onAppear { conversationVisibilityChanged() }
        .onDisappear { model.setConversationWindowFocused(false) }
        .onChange(of: conversationReadPresentation) { _, _ in conversationVisibilityChanged() }
        .onChange(of: groupReadPresentation) { _, _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in conversationVisibilityChanged() }
        .onReceive(NotificationCenter.default.publisher(for: AppWindowStateController.workspaceWindowAttachedNotification)) { _ in conversationVisibilityChanged() }
    }

    private struct ConversationReadPresentation: Equatable {
        let id: UUID
        let binding: DirectConversationAgentBinding?
        let newestMessageID: UUID?
        let newestDeliveryStatus: MessageDeliveryStatus?
        let lastActivityAt: Date?
        let generation: UInt64
    }

    private var conversationReadPresentation: ConversationReadPresentation? {
        guard model.canReadVisibleConversation, case .conversation(let id) = model.route,
              model.selection == id, !model.loadingMessageHistory.contains(id),
              let chat = model.selectedConversation, model.canMarkConversationRead(id: id) else { return nil }
        return .init(id: id, binding: chat.agentBinding, newestMessageID: chat.messages.last?.id,
            newestDeliveryStatus: chat.messages.last?.deliveryStatus,
            lastActivityAt: model.conversationUnreadState(id: id)?.lastActivityAt,
            generation: model.visibleConversationReadGeneration)
    }

    private struct GroupReadPresentation: Equatable {
        let id: UUID
        let memberIDs: [UUID]
        let messageIDs: [UUID]
        let lastActivityAt: Date?
        let generation: UInt64
    }

    private var groupReadPresentation: GroupReadPresentation? {
        guard let id = model.visibleGroupID, model.canReadVisibleGroup(id: id),
              let group = model.groups.first(where: { $0.id == id }),
              let messages = model.groupMessages[id] else { return nil }
        return .init(id: id, memberIDs: group.memberIDs, messageIDs: messages.map(\.id),
            lastActivityAt: model.groupUnreadState(id: id)?.lastActivityAt,
            generation: model.visibleConversationReadGeneration)
    }

    private func conversationVisibilityChanged() {
        let focused = scenePhase == .active && AppWindowStateController.shared.isWorkspaceWindowFocused
        model.setConversationWindowFocused(focused)
        guard focused else { return }
        if let presented = groupReadPresentation,
           let read = model.beginGroupRead(id: presented.id, action: .viewed(preserveManualUnread: true)) {
            let viewedAt = Date()
            Task { await model.recordGroupRead(read, at: viewedAt) }
            return
        }
        guard let presented = conversationReadPresentation,
              let canonicalRead = model.beginConversationRead(id: presented.id, action: .viewed(preserveManualUnread: true)) else { return }
        let viewedAt = Date(), epoch = model.visibleConversationReadEpoch
        Task {
            guard await model.recordConversationRead(canonicalRead, at: viewedAt) else { return }
            guard let read = await model.beginVisibleConversationRead(id: presented.id, epoch: epoch) else { return }
            await model.recordVisibleConversationRead(read, at: viewedAt)
        }
    }

    @ViewBuilder private var workspaceDetail: some View {
        switch model.route {
        case .conversation:
            if let conversation = model.selectedConversation { ChatDetailView(conversation: conversation) }
            else { GroupWorkspaceView() }
        case .search: SearchWorkspaceView()
        case .agents: AgentWorkspaceView()
        case .groups: GroupWorkspaceView()
        case .automations: AutomationWorkspaceView()
        case .channels: ChannelWorkspaceView()
        case .sharedRooms: SharedRoomsWorkspaceView()
        case .mcp: MCPWorkspaceView()
        case .computer: ComputerWorkspaceView()
        case .plugins: PluginsWorkspaceView()
        case .account: AccountWorkspaceView()
        case .hiddenChats: HiddenChatsView()
        case nil: GroupWorkspaceView()
        }
    }
}


private struct UpdateStatusPill: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let _ = uiLocale.identifier
        if !model.isUpdateRequired, let presentation = UpdatePillPresentation.make(state: model.updateState) {
            HStack {
                Spacer()
                if let percent = model.updateState.downloadProgressPercent {
                    ProgressView(value: Double(percent), total: 100)
                        .frame(width: 104)
                        .accessibilityLabel(Text(presentation.label))
                }
                Button {
                    perform(presentation.action)
                } label: {
                    Label(presentation.label, systemImage: presentation.symbolName)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(presentation.action == nil)
                .tint(presentation.isError ? Color.red : FiliconTheme.accent)
                .foregroundStyle(presentation.isError ? Color.red : FiliconTheme.textPrimary)
                .accessibilityIdentifier("update-status-pill")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(FiliconTheme.surface)
            .overlay(alignment: .bottom) { Rectangle().fill(FiliconTheme.border).frame(height: 0.7) }
        }
    }

    private func perform(_ action: UpdatePresentationAction?) {
        switch action {
        case .check: Task { await model.checkForUpdates() }
        case .download: Task { await model.downloadAvailableUpdate() }
        case .install: Task { await model.installStagedUpdate() }
        case nil: break
        }
    }
}

private struct RequiredUpdateOverlay: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let _ = uiLocale.identifier
        let presentation = RequiredUpdatePresentation.make(state: model.updateState)
        ZStack {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: presentation.isError ? "exclamationmark.triangle.fill" : "arrow.down.app.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(presentation.isError ? Color.red : Color.accentColor)
                Text(l10n("Update Required")).font(.title.bold())
                Text(l10n("This version of Filicon is below the required minimum version\(minimumSuffix)."))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text(presentation.status).multilineTextAlignment(.center)
                if let percent = model.updateState.downloadProgressPercent, percent < 100 {
                    ProgressView(value: Double(percent), total: 100)
                        .accessibilityLabel(Text(presentation.status))
                } else if presentation.action == nil {
                    ProgressView().controlSize(.small)
                } else if let label = presentation.actionLabel {
                    Button(label) { perform(presentation.action) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                if case .failed(let detail) = model.updateState {
                    Text(detail).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
                }
            }
            .padding(32)
            .frame(maxWidth: 440)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("required-update-overlay")
    }

    private var minimumSuffix: String {
        model.minimumRequiredVersion.map { " (\($0))" } ?? ""
    }

    private func perform(_ action: UpdatePresentationAction?) {
        switch action {
        case .check: Task { await model.checkForUpdates() }
        case .download: Task { await model.downloadAvailableUpdate() }
        case .install: Task { await model.installStagedUpdate() }
        case nil: break
        }
    }
}


private struct HiddenChatsView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let _ = uiLocale.identifier
        List {
            ForEach(model.hiddenConversations) { conversation in
                HStack {
                    VStack(alignment: .leading) {
                        Text(conversation.title)
                        Text(conversation.hiddenAt?.formatted() ?? l10n("Hidden")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(l10n("Restore")) { model.setConversationHidden(id: conversation.id, hidden: false) }
                    Button(l10n("Delete"), role: .destructive) { model.deleteConversation(id: conversation.id) }
                }
            }
        }
        .overlay {
            if model.hiddenConversations.isEmpty { ContentUnavailableView(l10n("No hidden chats"), systemImage: "archivebox") }
        }
        .navigationTitle(l10n("Hidden Chats"))
    }
}

private struct PluginsWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var tab: PluginBrowserTab = .marketplace
    @State private var type: PluginTypeFilter = .all
    @State private var ownership: PluginOwnership?
    @State private var query = ""
    @State private var selectedEntry: PluginCatalogEntry?
    @State private var showingImporter = false
    @State private var catalogURL = ""

    var body: some View {
        let _ = uiLocale.identifier
        VStack(spacing: 0) {
            ScrollView(.horizontal) {
            HStack {
                Picker(localized("Collection"), selection: $tab) {
                    Text(localized("Marketplace")).tag(PluginBrowserTab.marketplace)
                    Text(localized("Yours")).tag(PluginBrowserTab.yours)
                }.pickerStyle(.segmented).fixedSize()
                TextField(localized("Search plugins"), text: $query).textFieldStyle(.roundedBorder).frame(minWidth: 180)
                Picker(localized("Type"), selection: $type) {
                    Text(localized("All")).tag(PluginTypeFilter.all)
                    Text(localized("Connectors")).tag(PluginTypeFilter.connectors)
                    Text(localized("Skills")).tag(PluginTypeFilter.skills)
                }.fixedSize()
                Picker(localized("Owner"), selection: $ownership) {
                    Text(localized("All owners")).tag(nil as PluginOwnership?)
                    Text(localized("Public")).tag(Optional(PluginOwnership.publicMarketplace))
                    Text(localized("Team")).tag(Optional(PluginOwnership.team))
                    Text(localized("User")).tag(Optional(PluginOwnership.user))
                }.fixedSize()
                Button { Task { await model.reloadPlugins(forceCatalogRefresh: true) } } label: {
                    if model.isRefreshingPlugins { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }.disabled(model.isRefreshingPlugins)
                Button(localized("Import…")) { showingImporter = true }
            }.padding(12)
            }.fixedSize(horizontal: false, vertical: true)
            Divider()
            Group {
            if tab == .marketplace && model.pluginCatalogURLString.isEmpty {
                ContentUnavailableView {
                    Label(localized("Choose a plugin catalog"), systemImage: "puzzlepiece.extension")
                } description: {
                    Text(localized("Filicon accepts a generic HTTPS catalog, so plugin distribution is not tied to one AI vendor."))
                } actions: {
                    VStack(spacing: 12) {
                        TextField(l10n("https://…/catalog.json"), text: $catalogURL)
                            .textFieldStyle(.roundedBorder)
                        Button(localized("Use Catalog"), action: configureCatalog)
                            .buttonStyle(FiliconPrimaryButtonStyle())
                            .disabled(catalogURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }.frame(maxWidth: 340).padding(.horizontal, 16)
                }
            } else {
                List {
                    if tab == .marketplace {
                        ForEach(visibleCatalog) { entry in
                            Button { selectedEntry = entry } label: { catalogRow(entry) }.buttonStyle(.plain)
                        }
                        if visibleCatalog.isEmpty { Text(localized("No plugins match these filters.")).foregroundStyle(.secondary) }
                    } else {
                        PrivateSkillsSection()
                        Section(localized("Installed")) {
                            ForEach(visibleInstalled) { plugin in PluginInstalledRow(plugin: plugin) }
                            if visibleInstalled.isEmpty { Text(localized("No installed plugins match.")).foregroundStyle(.secondary) }
                        }
                        Section(localized("Skills")) {
                            ForEach(model.indexedPluginSkills) { skill in
                                VStack(alignment: .leading) {
                                    Text(skill.name)
                                    Text("\(skill.pluginName) · \(skill.description)").font(.caption).foregroundStyle(.secondary)
                                    Text(skill.filePath).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(localized("Plugins"))
        .task {
            catalogURL = model.pluginCatalogURLString
            await model.reloadPlugins(forceCatalogRefresh: false)
            consumeRequestedPlugin()
        }
        .onChange(of: model.requestedPluginID) { _, _ in consumeRequestedPlugin() }
        .sheet(item: $selectedEntry) { entry in PluginInstallSheet(entry: entry) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { Task { await model.importPlugin(from: url) } }
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
    }

    private var visibleCatalog: [PluginCatalogEntry] {
        let installed = Set(model.installedPlugins.map(\.id))
        let filter = PluginCatalogFilter(tab: tab, type: type, ownership: ownership, query: query)
        return model.pluginCatalogEntries.filter { $0.matches(filter, installedIDs: installed) }
    }

    private func localized(_ key: String) -> String {
        FiliconLocalization.string(key)
    }

    private func configureCatalog() {
        let value = catalogURL
        Task { await model.configurePluginCatalog(value) }
    }

    private var visibleInstalled: [InstalledPlugin] {
        model.installedPlugins.filter { plugin in
            if type == .connectors && plugin.manifest.connectors.isEmpty { return false }
            if type == .skills && plugin.manifest.skills.isEmpty { return false }
            if let ownership, plugin.ownership != ownership { return false }
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return needle.isEmpty || "\(plugin.manifest.name) \(plugin.manifest.description)".lowercased().contains(needle)
        }
    }

    private func consumeRequestedPlugin() {
        guard let id = model.requestedPluginID else { return }
        guard let entry = model.pluginCatalogEntries.first(where: { $0.id == id || $0.manifest.id == id }) else {
            if !model.isRefreshingPlugins {
                model.requestedPluginID = nil
                model.errorMessage = l10n("Plugin “\(id)” is not available in the configured catalogs.")
            }
            return
        }
        tab = .marketplace
        type = .all
        ownership = nil
        query = id
        selectedEntry = entry
        model.requestedPluginID = nil
    }

    private func catalogRow(_ entry: PluginCatalogEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.manifest.connectors.isEmpty ? "bolt" : "puzzlepiece.extension").font(.title2)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.manifest.displayName).fontWeight(.semibold)
                Text(entry.manifest.description).lineLimit(2).foregroundStyle(.secondary)
                HStack {
                    if !entry.manifest.connectors.isEmpty { Text(l10n("\(entry.manifest.connectors.count) connectors")) }
                    if !entry.manifest.skills.isEmpty { Text(l10n("\(entry.manifest.skills.count) skills")) }
                    Text(entry.ownership == .publicMarketplace ? localized("Public") : localized(entry.ownership.rawValue.capitalized))
                    if entry.policy == .required { Text(localized("Required")).foregroundStyle(.orange) }
                }.font(.caption)
            }
            Spacer()
            Text(model.installedPlugins.contains(where: { $0.id == entry.id }) ? localized("Installed") : localized("View"))
                .foregroundStyle(.secondary)
        }.padding(.vertical, 5)
    }
}

private struct PluginInstallSheet: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: PluginCatalogEntry
    @State private var values: [String: String] = [:]
    @State private var installing = false

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 16) {
            Text(entry.manifest.displayName).font(.title2.bold())
            Text(entry.manifest.description).foregroundStyle(.secondary)
            if let publisher = entry.publisher { LabeledContent(l10n("Publisher"), value: publisher) }
            LabeledContent(l10n("Version"), value: entry.manifest.version)
            if !entry.manifest.connectors.isEmpty {
                GroupBox(l10n("Connectors")) { ForEach(entry.manifest.connectors) { Text($0.name).frame(maxWidth: .infinity, alignment: .leading) } }
            }
            if !entry.manifest.skills.isEmpty {
                GroupBox(l10n("Skills")) { ForEach(entry.manifest.skills) { skill in VStack(alignment: .leading) { Text(skill.name); Text(skill.description).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading) } }
            }
            ForEach(entry.manifest.variables) { field in
                if field.kind == .secret {
                    SecureField(field.displayName + (field.required ? " *" : ""), text: valueBinding(field.name))
                } else {
                    TextField(field.displayName + (field.required ? " *" : ""), text: valueBinding(field.name))
                }
            }
            HStack {
                Spacer()
                Button(l10n("Cancel")) { dismiss() }
                Button(l10n("Install")) {
                    installing = true
                    Task {
                        await model.installPlugin(entry, setupValues: values)
                        installing = false
                        if model.installedPlugins.contains(where: { $0.id == entry.id }) { dismiss() }
                    }
                }
                .disabled(installing || entry.downloadURL == nil || !entry.policy.permitsInstall || missingRequiredValue)
            }
        }.padding(24).frame(width: 560)
    }

    private var missingRequiredValue: Bool {
        entry.manifest.variables.contains { $0.required && values[$0.name]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false }
    }
    private func valueBinding(_ name: String) -> Binding<String> {
        Binding(get: { values[name] ?? "" }, set: { values[name] = $0 })
    }
}

private struct PluginInstalledRow: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let plugin: InstalledPlugin
    @State private var toolName = ""

    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if !plugin.manifest.connectors.isEmpty {
                    Text(l10n("Connectors: \(plugin.manifest.connectors.map(\.name).joined(separator: ", "))"))
                }
                if !plugin.manifest.skills.isEmpty {
                    Text(l10n("Skills: \(plugin.manifest.skills.map(\.name).joined(separator: ", "))"))
                }
                ForEach(plugin.disabledToolNames.sorted(), id: \.self) { name in
                    Toggle(l10n("Disable \(name)"), isOn: Binding(
                        get: { plugin.disabledToolNames.contains(name) },
                        set: { disabled in Task { await model.setPluginToolDisabled(pluginID: plugin.id, toolName: name, disabled: disabled) } }
                    ))
                }
                HStack {
                    TextField(l10n("Tool name to disable"), text: $toolName)
                    Button(l10n("Disable")) {
                        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines); toolName = ""
                        Task { await model.setPluginToolDisabled(pluginID: plugin.id, toolName: name, disabled: true) }
                    }.disabled(toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(.top, 6)
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(plugin.manifest.displayName)
                    Text("\(plugin.manifest.version) · \(FiliconLocalization.string(plugin.policy.rawValue))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(l10n("Remove"), role: .destructive) { Task { await model.uninstallPlugin(id: plugin.id) } }
                    .disabled(!plugin.policy.permitsRemoval)
            }
        }
    }
}

private struct ComputerWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var endpoint = "http://127.0.0.1:6080/vnc.html"
    @State private var sessionToken = ""

    var body: some View {
        let _ = uiLocale.identifier
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(statusText, systemImage: statusIcon)
                    .foregroundStyle(statusColor)
                if model.computerSnapshot.phase == .pulling, let percent = model.computerSnapshot.pullPercent {
                    ProgressView(value: percent, total: 100).frame(width: 120)
                }
                Spacer()
                if model.activeVNCURL != nil {
                    if model.vncControlSnapshot?.owner == .agent {
                        Button(l10n("Give Back")) { Task { await model.giveBackVNCControl() } }
                    } else {
                        Button(l10n("Take Control")) { Task { await model.takeVNCControl() } }
                            .disabled(model.vncControlSnapshot?.userPresent == true)
                    }
                }
                takeoverStatus
                teachControls
            }
            .padding(12)
            Divider()
            if let url = model.activeVNCURL, let token = model.activeVNCToken {
                if model.computerSnapshot.phase == .crashedOut {
                    ContentUnavailableView {
                        Label(l10n("VNC renderer stopped repeatedly"), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(l10n("The renderer was stopped after four crashes within 60 seconds."))
                    } actions: {
                        Button(l10n("Try again")) { Task { await model.recoverVNCRenderer() } }
                        Button(l10n("Disconnect")) { Task { await model.disconnectVNC() } }
                    }
                } else {
                    VNCWebView(
                        url: url,
                        sessionToken: token,
                        accountID: model.activeVNCAccountID ?? model.vncAccountID,
                        computerID: model.activeVNCComputerID ?? model.vncComputerID,
                        onRendererCrash: { Task { await model.noteVNCRendererCrash() } },
                        onVisible: { Task { await model.recoverVNCRenderer() } },
                        onUserPresence: { present in
                            Task { await model.reportVNCUserPresence(present) }
                        }
                    )
                    .accessibilityLabel(l10n("Remote computer viewer"))
                    .overlay(alignment: .topTrailing) {
                        Button(l10n("Disconnect")) { Task { await model.disconnectVNC() } }
                            .padding(8)
                    }
                }
            } else {
                Form {
                    Section(l10n("VNC connection")) {
                        TextField(l10n("http://127.0.0.1:6080/vnc.html or HTTPS URL"), text: $endpoint)
                            .textContentType(.URL)
                        SecureField(l10n("Session token"), text: $sessionToken)
                        Text(l10n("Only loopback HTTP or the exact HTTPS origin entered here is accepted. The top-level VNC page must be /vnc.html and present the same session token."))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(l10n("Connect")) {
                            let endpoint = endpoint
                            let token = sessionToken
                            sessionToken = ""
                            Task { await model.connectVNC(endpoint: endpoint, sessionToken: token) }
                        }
                        .disabled(endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sessionToken.isEmpty)
                    }
                    RemoteComputerControlsView()
                    Section(l10n("Teach recording")) {
                        Text(l10n("Teach records a private ScreenCaptureKit monitor for at most 10 minutes. Incomplete crash artifacts are quarantined at next launch."))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(l10n("Open Screen Recording Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(maxWidth: 720)
            }
        }
        .navigationTitle(l10n("Computer"))
        .onDisappear { Task { await model.shutdownComputerIntegration() } }
    }

    @ViewBuilder private var teachControls: some View {
        if let policy = model.teachStatus.maskingPolicy {
            Label(l10n("\(model.teachStatus.maskedWindowCount) masked"), systemImage: "eye.slash")
                .font(.caption)
            Label(l10n("\(model.teachStatus.pausedSensitiveWindowCount) paused"), systemImage: "pause.circle")
                .font(.caption)
                .foregroundStyle(model.teachStatus.pausedSensitiveWindowCount > 0 ? .orange : .secondary)
            Text(l10n("Policy v\(policy.version) · \(policy.failClosed ? "fail closed" : "permissive")"))
                .font(.caption2).foregroundStyle(.secondary)
        }
        switch model.teachStatus.phase {
        case .idle:
            if model.teachStatus.savedVideoURL != nil {
                Button(l10n("Attach recording")) { Task { await model.attachTeachRecording() } }
            }
            Button { Task { await model.startTeachRecording() } } label: {
                Label(l10n("Teach"), systemImage: "record.circle")
            }
        case .starting, .recovering:
            ProgressView().controlSize(.small)
            Text(model.teachStatus.phase == .starting ? l10n("Starting recording…") : l10n("Recovering recordings…"))
                .font(.caption).foregroundStyle(.secondary)
        case .recording:
            Label(l10n("Recording"), systemImage: "record.circle.fill").foregroundStyle(.red)
            Button(l10n("Save")) { Task { await model.stopTeachRecording(save: true) } }
            Button(l10n("Discard"), role: .destructive) { Task { await model.stopTeachRecording(save: false) } }
        case .finalizing:
            ProgressView().controlSize(.small)
            Text(l10n("Finalizing…")).font(.caption).foregroundStyle(.secondary)
        case .failed:
            Label(model.teachStatus.errorMessage ?? l10n("Recording failed"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
            Button(l10n("Retry")) { Task { await model.startTeachRecording() } }
        }
    }

    @ViewBuilder private var takeoverStatus: some View {
        if let snapshot = model.vncControlSnapshot {
            Label(snapshot.owner == .agent ? l10n("Agent control") : l10n("User control"),
                  systemImage: snapshot.owner == .agent ? "cpu" : "person.fill")
                .font(.caption)
            if snapshot.userPresent {
                Text(l10n("User present")).font(.caption).foregroundStyle(.orange)
            } else if let deadline = snapshot.lease?.deadlineMilliseconds {
                Text(l10n("Lease until \(Date(timeIntervalSince1970: Double(deadline) / 1_000).formatted(date: .omitted, time: .standard))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var statusText: String {
        switch model.computerSnapshot.phase {
        case .off: l10n("Off")
        case .starting: l10n("Starting")
        case .sleeping: l10n("Sleeping")
        case .local: l10n("This Mac")
        case .running: l10n("Connected")
        case .pulling: l10n("Downloading computer image")
        case .crashedOut: l10n("Renderer stopped")
        }
    }

    private var statusIcon: String {
        switch model.computerSnapshot.phase {
        case .running, .local: "checkmark.circle.fill"
        case .pulling, .starting: "arrow.triangle.2.circlepath"
        case .crashedOut: "exclamationmark.triangle.fill"
        case .off, .sleeping: "moon.zzz"
        }
    }

    private var statusColor: Color {
        switch model.computerSnapshot.phase {
        case .running, .local: .green
        case .crashedOut: .red
        default: .secondary
        }
    }
}

private struct FiliconChatHeader: View {
    @Environment(\.locale) private var uiLocale
    let title: String
    let providerName: String
    let modelName: String
    let isWorking: Bool
    let isLoadingCatalog: Bool
    let onConfiguration: () -> Void
    let onFind: () -> Void
    let onOutline: () -> Void

    var body: some View {
        let _ = uiLocale.identifier
        HStack(spacing: 11) {
            PetAvatarImage(pet: .codex).frame(width: 28, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FiliconTheme.textPrimary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(providerName).lineLimit(1)
                    Text("·").foregroundStyle(FiliconTheme.textTertiary)
                    Text(modelName).lineLimit(1)
                    if isWorking {
                        Text(l10n("· Working"))
                            .foregroundStyle(FiliconTheme.accent)
                    } else if isLoadingCatalog {
                        ProgressView().controlSize(.mini)
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(FiliconTheme.textSecondary)
            }
            Spacer(minLength: 10)
            FiliconIconButton(label: l10n("Model and provider settings"), systemName: "slider.horizontal.3", action: onConfiguration)
            FiliconIconButton(label: l10n("Find in Chat (⌘F)"), systemName: "magnifyingglass", action: onFind)
            FiliconIconButton(label: l10n("Full conversation"), systemName: "list.bullet", action: onOutline)
        }
        .padding(.horizontal, 20)
        .frame(height: 54)
        .background(FiliconTheme.canvas)
    }
}

struct ChatConfigurationPopover: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let conversation: Conversation
    @State private var recoveredConversationID: UUID?

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(l10n("Model settings")).font(.headline)
                Spacer()
                Button {
                    Task { await model.refreshModels(forceRefresh: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(model.isLoadingModelSelection)
                .help(l10n("Refresh model catalog"))
            }
            Picker(l10n("Provider"), selection: Binding(
                get: { model.pendingModelProviderID ?? conversation.providerID },
                set: { model.updateRoute(providerID: $0) }
            )) {
                if model.chatGPTPlanAccountIsUnavailable(for: conversation.providerID) {
                    Text(l10n("ChatGPT plan") + " · " + l10n("Unavailable"))
                        .tag(conversation.providerID)
                        .disabled(true)
                }
                ForEach(model.descriptors) { descriptor in
                    Text(AppModel.isChatGPTPlanRoute(descriptor.id) ? l10n("ChatGPT plan") : descriptor.displayName)
                        .tag(descriptor.id)
                }
            }
            .pickerStyle(.menu)
            .disabled(conversation.agentBinding != nil)
            Picker(l10n("Model"), selection: Binding(
                get: { conversation.modelID },
                set: { model.updateRoute(providerID: conversation.providerID, modelID: $0) }
            )) {
                ForEach(model.availableModels) { model in
                    Text(ProviderCatalogPresentation.modelLabel(model)).tag(model.id)
                }
            }
            .pickerStyle(.menu)
            .disabled(conversation.agentBinding != nil || model.pendingModelProviderID != nil
                || model.availableModels.isEmpty)
            if let binding = conversation.agentBinding {
                Text(model.agents.first(where: { $0.id == binding.agentID })?.name
                    ?? l10n("The selected agent is unavailable."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(l10n("Sync agent model")) {
                    Task { await model.syncAgentModel(conversationID: conversation.id) }
                }
                .disabled(model.isConversationWorking(conversation.id)
                    || model.synchronizingAgentConversations.contains(conversation.id))
                Button(l10n("Recover agent messages")) {
                    Task { await recoverButtonTapped() }
                }
                .help(l10n("Restore saved peer messages without running agents. Deleted chats stay deleted."))
                .disabled(model.isConversationWorking(conversation.id)
                    || model.synchronizingAgentConversations.contains(conversation.id))
                if recoveredConversationID == conversation.id {
                    Text(l10n("Saved peer messages restored."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Picker(l10n("Reasoning"), selection: Binding(
                get: { conversation.reasoningEffort },
                set: { model.setReasoningEffort($0) }
            )) {
                ForEach(model.supportedReasoningEfforts, id: \.self) { effort in
                    Text(ProviderCatalogPresentation.reasoningLabel(effort)).tag(effort)
                }
            }
            .pickerStyle(.menu)
            .disabled(model.selectedModel == nil || model.pendingModelProviderID != nil
                || model.synchronizingAgentConversations.contains(conversation.id))
            HStack(spacing: 5) {
                if model.isLoadingModelSelection { ProgressView().controlSize(.small) }
                Text(model.modelCatalogStatusLabel)
                if let updated = model.modelCatalogLastUpdated {
                    Text(updated, style: .relative)
                }
            }
            .font(.caption)
            .foregroundStyle(model.modelCatalogError == nil && !model.isModelCatalogStale ? FiliconTheme.textTertiary : FiliconTheme.warning)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(l10n("Model catalog status: \(model.modelCatalogStatusLabel)"))
            if let configurationError = model.selectedConversationConfigurationError, !model.isLoadingModelSelection {
                Text(FiliconLocalization.message(configurationError))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let usage = model.selectedProviderUsage, usage.requests > 0 {
                Text(l10n("\(usage.requests.formatted()) requests · \(usage.inputTokens.formatted()) in / \(usage.outputTokens.formatted()) out"))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(FiliconTheme.textTertiary)
            }
        }
        .padding(16)
        .frame(width: 310)
        .background(FiliconTheme.surface)
    }

    private func recoverButtonTapped() async {
        let id = conversation.id
        recoveredConversationID = nil
        if await model.recoverDirectPeerMessages(conversationID: id) { recoveredConversationID = id }
    }
}

struct ChatDetailView: View {
    private struct LegacyDraftRemoval {
        let value: StagedLegacyComposerDraft
        let conversationID: UUID
        let accountID: String
        let scopeEpoch: UInt64
    }
    private struct PreservedDraftRemoval {
        let value: PreservedComposerDraft
        let conversationID: UUID
        let accountID: String
        let scopeEpoch: UInt64
    }
    @Environment(\.locale) private var uiLocale
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject private var model: AppModel
    let conversation: Conversation
    @State private var showingImporter = false
    @State private var mcpBrowser: MCPResourceBrowserSession?
    @State private var showingFind = false
    @State private var showingOutline = false
    @State private var showingConfiguration = false
    @State private var confirmingLegacyRemoval = false
    @State private var legacyRemoval: LegacyDraftRemoval?
    @State private var confirmingPreservedRemoval = false
    @State private var preservedRemoval: PreservedDraftRemoval?
    @State private var transcript: TranscriptPresentationState
    @State private var replyJumpTargetID: UUID?
    @FocusState private var findFieldFocused: Bool

    private var title: String {
        conversation.title == "New conversation" ? l10n("New Conversation") : conversation.title
    }

    private var providerName: String {
        if AppModel.isChatGPTPlanRoute(conversation.providerID) { return l10n("ChatGPT plan") }
        return model.descriptors.first(where: { $0.id == conversation.providerID })?.displayName
            ?? conversation.providerID.rawValue
    }

    private var hasComposerContent: Bool {
        !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.pendingAttachments.isEmpty
    }

    private var composerSendBlock: String? {
        if model.isImportingAttachments(in: conversation.id) {
            return l10n("Wait for attachments to finish importing before sending.")
        }
        return model.selectedProviderCredentialIssue.map { FiliconLocalization.message($0.message) }
            ?? model.selectedConversationConfigurationError
            ?? model.pendingAttachmentSupportError
    }

    init(conversation: Conversation) {
        self.conversation = conversation
        _transcript = State(initialValue: TranscriptPresentationState(messages: conversation.messages))
    }

    var body: some View {
        let _ = uiLocale.identifier
        let references = model.directMessageReferences(for: conversation.id)
        let referenceGeneration = model.directReferenceGeneration
        let activityCheck = model.conversationSpendGuardPresentation(id: conversation.id)
        VStack(spacing: 0) {
            FiliconChatHeader(
                title: title,
                providerName: providerName,
                modelName: model.availableModels.first(where: { $0.id == conversation.modelID })?.displayName ?? conversation.modelID.rawValue,
                isWorking: model.isConversationWorking(conversation.id),
                isLoadingCatalog: model.isLoadingModelSelection,
                onConfiguration: { showingConfiguration.toggle() },
                onFind: openFind,
                onOutline: { showingOutline = true }
            )
            .popover(isPresented: $showingConfiguration, arrowEdge: .bottom) {
                ChatConfigurationPopover(conversation: conversation)
                    .environmentObject(model)
            }
            if showingFind {
                findBar
            }
            ScrollViewReader { proxy in
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        Spacer(minLength: 16)
                        LazyVStack(alignment: .leading, spacing: 16) {
                        if conversation.messages.isEmpty && activityCheck == nil && !model.loadingMessageHistory.contains(conversation.id) {
                            VStack(spacing: 14) {
                                PetAvatarImage(pet: .codex).frame(width: 72, height: 80)
                                Text(l10n("No messages"))
                                    .font(.callout)
                                    .foregroundStyle(FiliconTheme.textSecondary)
                            }.frame(maxWidth: .infinity).padding(.vertical, 64)
                        }
                        if conversation.messages.isEmpty && model.loadingMessageHistory.contains(conversation.id) {
                            ProgressView(l10n("Loading messages…"))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                        if model.selectedConversationHasOlderMessages {
                            Button {
                                Task { await model.loadOlderMessages() }
                            } label: {
                                if model.loadingMessageHistory.contains(conversation.id) {
                                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                                } else {
                                    Label(l10n("Load older messages"), systemImage: "arrow.up.circle")
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(model.loadingMessageHistory.contains(conversation.id))
                            .padding(.bottom, 4)
                        }
                        ForEach(transcript.visibleMessages(from: conversation.messages)) { message in
                            TranscriptMessageView(
                                message: message,
                                conversation: conversation,
                                inlineReferences: references,
                                referenceGeneration: referenceGeneration,
                                isFindMatch: transcript.isMatch(message.id),
                                isActiveFindMatch: transcript.activeMatchID == message.id,
                                isReplyJumpTarget: replyJumpTargetID == message.id,
                                onJumpToMessage: { referenceTapped($0, generation: referenceGeneration, proxy: proxy) }
                            )
                            .id(message.id)
                        }
                        if let activityCheck, !transcript.visibleMessages(from: conversation.messages).contains(where: { $0.id == activityCheck.transcriptEntryID }) {
                            ConversationAutomationSpendGuardCard(presentation: activityCheck)
                                .id(activityCheck.transcriptEntryID)
                        }
                        }
                        .frame(maxWidth: 690)
                        Spacer(minLength: 16)
                    }
                    .padding(.top, 26)
                    .padding(.bottom, 28)
                }
                .background(FiliconTheme.canvas)
                .onChange(of: transcript.activeMatchID) { _, id in
                    guard let id else { return }
                    DispatchQueue.main.async {
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                .onAppear {
                    if let id = model.requestedMessageJumpID { performGlobalJump(id, proxy: proxy) }
                }
                .onChange(of: model.requestedMessageJumpID) { _, id in
                    guard let id else { return }
                    performGlobalJump(id, proxy: proxy)
                }
                .onChange(of: activityCheck?.transcriptEntryID) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
            WorkspaceFolderAccessPanel(conversationID: conversation.id)
                .padding(.horizontal, 24)
            MCPApprovalPanel()
            if recoveryPanelCount > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    Text(l10n("Scroll to see all saved drafts."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal).padding(.top, 8)
                    ScrollView { composerRecoveryPanels }
                        .frame(maxHeight: 170).scrollIndicators(.visible)
                }.background(FiliconTheme.canvas)
            } else {
                composerRecoveryPanels
            }
            if let issue = model.selectedProviderCredentialIssue {
                ViewThatFits(in: .horizontal) {
                    HStack { credentialRecoveryText(issue); openProviderSettingsButton }
                    VStack(alignment: .leading) { credentialRecoveryText(issue); openProviderSettingsButton }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            } else if model.chatGPTPlanAccountIsUnavailable(for: conversation.providerID),
                      let message = model.selectedConversationConfigurationError {
                ViewThatFits(in: .horizontal) {
                    HStack { chatGPTAccountRecoveryText(message); openChatGPTAccountSettingsButton }
                    VStack(alignment: .leading) { chatGPTAccountRecoveryText(message); openChatGPTAccountSettingsButton }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }
            if !model.pendingAttachments.isEmpty {
                let incompatibleIDs = Set(model.incompatibleDraftAttachments.map(\.id))
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(model.pendingAttachments) { attachment in
                            HStack {
                                AttachmentCard(attachment: attachment,
                                    isInvalid: model.invalidDraftAttachmentIDs.contains(attachment.id),
                                    isIncompatible: incompatibleIDs.contains(attachment.id))
                                Button { model.removePendingAttachment(id: attachment.id) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(l10n("Remove attachment") + ": " + attachment.filename)
                                    .help(l10n("Remove attachment"))
                            }
                        }
                    }.padding(.horizontal).padding(.top, 8)
                }.scrollIndicators(.hidden)
                if let message = model.pendingAttachmentSupportError {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(FiliconTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                }
            }
            if let replyID = model.replyingToMessageID,
               let reply = conversation.messages.first(where: { $0.id == replyID })
                    ?? model.restoredReplyPreview.flatMap({ $0.id == replyID ? $0 : nil }) {
                let preview = ReplyPreviewPresentation.make(for: reply)
                HStack(spacing: 8) {
                    Image(systemName: preview.symbolName)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(l10n("Replying to \(preview.label)")).font(.caption.bold())
                        Text(preview.detail).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.cancelReply() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }.padding(.horizontal).padding(.top, 8)
            }
            if !referencedWorkflows.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(referencedWorkflows) { workflow in
                            Label(workflow.name, systemImage: "point.3.connected.trianglepath.dotted")
                                .font(.caption)
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(.quaternary, in: Capsule())
                                .accessibilityLabel(l10n("Referenced workflow \(workflow.name)"))
                        }
                    }.padding(.horizontal)
                }.scrollIndicators(.hidden)
            }
            if WorkflowComposerReferences.query(in: model.draft) != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("Reference a skill")).font(.caption.bold()).foregroundStyle(.secondary)
                    if workflowSuggestions.isEmpty {
                        Text(l10n("No matching enabled manual workflows"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach(workflowSuggestions) { suggestion in
                                    Button {
                                        model.draft = WorkflowComposerReferences.inserting(suggestion, into: model.draft)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(suggestion.name).fontWeight(.semibold)
                                            if !suggestion.description.isEmpty {
                                                Text(suggestion.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }.padding(.horizontal, 8).padding(.vertical, 5)
                                    }
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("workflow-suggestion-\(suggestion.id)")
                                }
                            }
                        }.scrollIndicators(.hidden)
                    }
                }.padding(.horizontal).padding(.top, 6)
            }
            VStack(alignment: .leading, spacing: 5) {
                TextField(l10n("Message"), text: $model.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(FiliconTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .onSubmit {
                        guard hasComposerContent else { return }
                        Task { await model.sendButtonTapped() }
                    }
                    .help(l10n("Type / after a space to reference an enabled workflow"))
                composerActions
            }
            .padding(9)
            .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(FiliconTheme.borderStrong, lineWidth: 0.8))
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 17)
            .background(FiliconTheme.canvas)
            .disabled(!model.isComposerAvailable)
        }.navigationTitle(title).task(id: conversation.id) { await chatPresented() }
            .confirmationDialog(l10n("Remove saved draft copy?"), isPresented: $confirmingLegacyRemoval,
                titleVisibility: .visible, presenting: legacyRemoval) { request in
                Button(l10n("Remove saved copy"), role: .destructive) {
                    Task { await model.discardStagedComposerDraft(request.value, conversationID: request.conversationID,
                        accountID: request.accountID, scopeEpoch: request.scopeEpoch) }
                }
            }
            .confirmationDialog(l10n("Remove saved draft copy?"), isPresented: $confirmingPreservedRemoval,
                titleVisibility: .visible, presenting: preservedRemoval) { request in
                Button(l10n("Remove saved copy"), role: .destructive) {
                    Task { await model.discardPreservedComposerDraft(request.value, conversationID: request.conversationID,
                        accountID: request.accountID, scopeEpoch: request.scopeEpoch) }
                }
            }
            .task(id: "\(conversation.id)-\(conversation.messages.contains { $0.role == .assistant && $0.text.contains("sand-msg:") })") {
                await model.prepareDirectMessageReferences(for: conversation.id)
            }
            .onChange(of: conversation.id) { _, _ in
                transcript.reset(messages: conversation.messages)
                showingFind = false
            }
            .onChange(of: conversation.messages) { _, messages in
                transcript.synchronize(messages: messages)
            }
            .onReceive(NotificationCenter.default.publisher(for: .filiconFindInChat)) { notification in
                guard (notification.object as? UUID) == conversation.id else { return }
                openFind()
            }
            .dropDestination(for: URL.self) { urls, _ in
                model.importAttachments(urls)
                return !urls.isEmpty
            } isTargeted: { _ in }
            .onDisappear { model.voiceComposer.cancel() }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result { case .success(let urls): model.importAttachments(urls); case .failure(let error): model.errorMessage = error.localizedDescription }
            }
            .sheet(item: $mcpBrowser) { session in
                MCPResourceBrowserView(session: session).environmentObject(model)
            }
            .sheet(isPresented: $showingOutline) {
                ConversationOutlineView(
                    title: title,
                    items: ConversationOutlineProjection.make(messages: conversation.messages)
                ) { id in
                    guard transcript.exposeMessage(id: id, in: conversation.messages) else { return }
                    replyJumpTargetID = id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        guard replyJumpTargetID == id else { return }
                        withAnimation { replyJumpTargetID = nil }
                    }
                }
            }
    }

    private var composerActions: some View {
        HStack(spacing: 6) {
            FiliconIconButton(label: l10n("Attach"), systemName: "paperclip", size: 32) { showingImporter = true }
                .disabled(model.isImportingAttachments(in: conversation.id) || !model.selectedModelSupportsAttachments)
                .help(model.selectedModelAttachmentError ?? l10n("Attach a file"))
            FiliconIconButton(label: l10n("Paste files"), systemName: "doc.on.clipboard", size: 32) { model.pasteAttachments() }
                .disabled(!model.selectedModelSupportsAttachments)
                .help(model.selectedModelAttachmentError ?? l10n("Paste a file or image"))
            Menu {
                ForEach(model.mcpAccountDefinitions) { definition in
                    ForEach(definition.accounts) { slot in
                        Button("\(definition.displayName) · \(slot.displayName)") {
                            mcpBrowser = model.makeMCPResourceBrowser(definition: definition, slot: slot,
                                                                       conversationID: conversation.id)
                        }
                        .disabled(!model.canBrowseMCPResources(definition: definition, slot: slot))
                    }
                }
            } label: {
                Image(systemName: "server.rack").frame(width: 32, height: 32)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(l10n("Add MCP content"))
            .help(l10n("Browse MCP resources and prompts"))
            .disabled(!model.isCurrentComposerDraftReady || !model.mcpAccountDefinitions.contains { definition in
                definition.accounts.contains { model.canBrowseMCPResources(definition: definition, slot: $0) }
            })

            Spacer(minLength: 8)

            VoiceComposerControls(
                controller: model.voiceComposer,
                accept: model.acceptVoiceResult,
                supportsAudio: model.selectedModelSupportsAudio,
                unsupportedAudioHelp: model.selectedModelAudioError
            )
            let isWorking = model.isConversationWorking(conversation.id)
            if isWorking {
                FiliconIconButton(label: l10n("Stop"), systemName: "stop.fill", size: 32, isDestructive: true, action: model.cancel)
            }
            if !isWorking || (model.canPrioritizeIncomingWithHumanMessage(conversation.id) && hasComposerContent) {
                let canSend = hasComposerContent && composerSendBlock == nil
                FiliconIconButton(label: l10n("Send"), systemName: "arrow.up", size: 32, isProminent: true) {
                    Task { await model.sendButtonTapped() }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.45)
                .help(composerSendBlock ?? l10n("Send message"))
            }
        }
    }

    private var recoveryPanelCount: Int {
        guard model.selection == conversation.id else { return 0 }
        return (model.hasUnassignedComposerDraft ? 1 : 0) + (model.stagedLegacyComposerDraft == nil ? 0 : 1)
            + (model.preservedComposerDrafts.isEmpty ? 0 : 1)
    }

    private func credentialRecoveryText(_ issue: ProviderCredentialIssue) -> some View {
        Label(FiliconLocalization.message(issue.message), systemImage: "key")
            .font(.callout)
            .foregroundStyle(FiliconTheme.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var openProviderSettingsButton: some View {
        Button(l10n("Open AI Provider Settings")) {
            model.requestedSettingsDestination = .provider(conversation.providerID)
            openSettings()
        }
        .controlSize(.small)
    }

    private func chatGPTAccountRecoveryText(_ message: String) -> some View {
        Label(message, systemImage: "person.crop.circle.badge.exclamationmark")
            .font(.callout)
            .foregroundStyle(FiliconTheme.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var openChatGPTAccountSettingsButton: some View {
        Button(l10n("Open ChatGPT Account Settings")) {
            model.requestedSettingsDestination = .provider(conversation.providerID)
            openSettings()
        }
        .controlSize(.small)
        .accessibilityIdentifier("open-chatgpt-account-settings")
    }

    @ViewBuilder private var composerRecoveryPanels: some View {
        if model.selection == conversation.id, model.hasUnassignedComposerDraft {
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("An older draft is available. Choose this account to recover it."))
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Button(l10n("Recover older draft")) { Task { await model.stageUnassignedComposerDraft() } }
                    .disabled(model.stagedLegacyComposerDraft != nil)
                    .accessibilityIdentifier("recover-older-draft")
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal).padding(.top, 8).background(FiliconTheme.canvas)
        }
        if model.selection == conversation.id, let staged = model.stagedLegacyComposerDraft {
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Saved draft copy")).font(.caption.bold())
                Text(l10n("The older app may still keep its original draft."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !model.draft.isEmpty || model.replyingToMessageID != nil {
                    Text(l10n("Restoring saves the current draft as another copy."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(staged.draft.text.isEmpty ? l10n("Reply target saved") : staged.draft.text)
                        .font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 64)
                HStack {
                    Button(l10n("Restore")) { Task { await model.restoreStagedComposerDraft() } }
                        .disabled(!model.isCurrentComposerDraftReady)
                        .accessibilityIdentifier("restore-older-draft")
                    Button(l10n("Remove saved copy")) {
                        legacyRemoval = LegacyDraftRemoval(value: staged, conversationID: conversation.id,
                            accountID: model.settings.accountScope ?? "local", scopeEpoch: model.composerScopeEpoch)
                        confirmingLegacyRemoval = true
                    }.accessibilityIdentifier("remove-older-draft")
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.top, 8)
                .background(FiliconTheme.canvas)
        }
        if model.selection == conversation.id, let preserved = model.preservedComposerDrafts.first {
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n("Earlier draft saved")).font(.caption.bold())
                if model.preservedComposerDrafts.count > 1 {
                    Text(l10n("More saved drafts are available.")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.draft.isEmpty || model.replyingToMessageID != nil {
                    Text(l10n("Restoring saves the current draft as another copy."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    Text(preserved.draft.text.isEmpty ? l10n("Reply target saved") : preserved.draft.text)
                        .font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 64)
                HStack {
                    Button(l10n("Restore")) { Task { await model.restorePreservedComposerDraft(preserved) } }
                        .disabled(!model.isCurrentComposerDraftReady)
                        .accessibilityIdentifier("restore-preserved-draft")
                    Button(l10n("Remove saved copy")) {
                        preservedRemoval = PreservedDraftRemoval(value: preserved, conversationID: conversation.id,
                            accountID: model.settings.accountScope ?? "local", scopeEpoch: model.composerScopeEpoch)
                        confirmingPreservedRemoval = true
                    }.accessibilityIdentifier("remove-preserved-draft")
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.top, 8)
                .background(FiliconTheme.canvas)
        }
    }

    private func chatPresented() async {
        await model.reloadAutomationDetails()
        guard !Task.isCancelled else { return }
        await model.refreshModels()
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(l10n("Find in this chat"), text: Binding(
                get: { transcript.query },
                set: { transcript.setQuery($0, messages: conversation.messages) }
            ))
            .textFieldStyle(.plain)
            .focused($findFieldFocused)
            .onSubmit { _ = transcript.selectNext(messages: conversation.messages) }
            Text(transcript.matchPositionLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 50, alignment: .trailing)
            Button { _ = transcript.selectPrevious(messages: conversation.messages) } label: {
                Label(l10n("Previous match"), systemImage: "chevron.up")
            }
            .labelStyle(.iconOnly)
            .disabled(transcript.matchIDs.isEmpty)
            Button { _ = transcript.selectNext(messages: conversation.messages) } label: {
                Label(l10n("Next match"), systemImage: "chevron.down")
            }
            .labelStyle(.iconOnly)
            .disabled(transcript.matchIDs.isEmpty)
            Button(action: closeFind) { Label(l10n("Close Find"), systemImage: "xmark") }
                .labelStyle(.iconOnly)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func openFind() {
        showingFind = true
        DispatchQueue.main.async { findFieldFocused = true }
        if model.selectedConversationHasOlderMessages {
            Task {
                do { try await model.loadAllMessages(for: conversation.id) }
                catch { model.errorMessage = error.localizedDescription }
            }
        }
    }

    private func closeFind() {
        showingFind = false
        transcript.setQuery("", messages: conversation.messages)
    }

    private var workflowSuggestions: [WorkflowComposerSuggestion] {
        WorkflowComposerReferences.suggestions(in: model.draft, workflows: model.workflows)
    }

    private var referencedWorkflows: [AgentWorkflow] {
        WorkflowComposerReferences.referencedWorkflows(in: model.draft, workflows: model.workflows)
    }

    private func performGlobalJump(_ id: UUID, proxy: ScrollViewProxy) {
        guard transcript.exposeMessage(id: id, in: conversation.messages) else { return }
        replyJumpTargetID = id
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(id, anchor: .center) }
            model.consumeRequestedMessageJump(id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard replyJumpTargetID == id else { return }
            withAnimation { replyJumpTargetID = nil }
        }
    }

    private func referenceTapped(_ id: UUID, generation: UInt64, proxy: ScrollViewProxy) {
        guard generation == model.directReferenceGeneration,
              model.selection == conversation.id, let current = model.selectedConversation,
              transcript.exposeMessage(id: id, in: current.messages) else { return }
        replyJumpTargetID = id
        DispatchQueue.main.async {
            guard generation == model.directReferenceGeneration, model.selection == conversation.id,
                  model.selectedConversation?.messages.contains(where: { $0.id == id }) == true else { return }
            withAnimation { proxy.scrollTo(id, anchor: .center) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard generation == model.directReferenceGeneration,
                  model.selection == conversation.id, replyJumpTargetID == id else { return }
            withAnimation { replyJumpTargetID = nil }
        }
    }
}

private struct VoiceComposerControls: View {
    @Environment(\.locale) private var uiLocale
    @ObservedObject var controller: VoiceComposerController
    let accept: () -> Void
    let supportsAudio: Bool
    let unsupportedAudioHelp: String?

    var body: some View {
        let _ = uiLocale.identifier
        switch controller.phase {
        case .idle:
            FiliconIconButton(label: l10n("Record voice message"), systemName: "mic", size: 32, action: controller.startRecording)
            .disabled(!supportsAudio)
            .help(unsupportedAudioHelp ?? l10n("Record voice message"))
        case .requestingMicrophonePermission:
            ProgressView().controlSize(.small).help(l10n("Requesting microphone access…"))
            Button(l10n("Cancel"), action: controller.cancel).controlSize(.small)
        case .recording(let elapsed):
            WaveformStrip(samples: controller.waveformSamples)
                .frame(width: 92, height: 25)
                .accessibilityLabel(l10n("Live microphone level"))
            Text(elapsed.formattedVoiceDuration).font(.system(.caption, design: .monospaced))
            Button(action: controller.stopAndTranscribe) {
                Label(l10n("Stop and transcribe"), systemImage: "stop.circle.fill")
            }.labelStyle(.iconOnly).foregroundStyle(.red).help(l10n("Stop and transcribe"))
            Button(action: controller.cancel) { Image(systemName: "xmark") }
                .buttonStyle(.plain).help(l10n("Cancel recording"))
        case .transcribing:
            ProgressView().controlSize(.small)
            Text(l10n("Transcribing…")).font(.caption).foregroundStyle(.secondary)
            Button(l10n("Cancel"), action: controller.cancel).controlSize(.small)
        case .ready:
            WaveformStrip(samples: controller.waveformSamples).frame(width: 70, height: 22)
            Button(l10n("Use Recording"), action: accept).controlSize(.small)
            Button(action: controller.retry) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).help(l10n("Record again"))
            Button(action: controller.cancel) { Image(systemName: "trash") }
                .buttonStyle(.plain).help(l10n("Discard recording"))
        case .permissionDenied:
            Label(l10n("Microphone access denied"), systemImage: "mic.slash").font(.caption).foregroundStyle(.red)
            Button(l10n("Settings")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }.controlSize(.small)
            Button(l10n("Retry"), action: controller.retry).controlSize(.small)
        case .tooShort(let minimum):
            Text(l10n("Recording must be at least \(minimum, specifier: "%.1f")s")).font(.caption).foregroundStyle(.orange)
            Button(l10n("Retry"), action: controller.retry).controlSize(.small)
            Button(l10n("Cancel"), action: controller.cancel).controlSize(.small)
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(message)
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
            Button(l10n("Retry"), action: controller.retry).controlSize(.small)
            Button(l10n("Cancel"), action: controller.cancel).controlSize(.small)
        }
    }
}

private struct WaveformStrip: View {
    @Environment(\.locale) private var uiLocale
    let samples: [Float]
    var body: some View {
        let _ = uiLocale.identifier
        GeometryReader { proxy in
            let values = Array(samples.suffix(36))
            HStack(alignment: .center, spacing: 1) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, sample in
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(maxWidth: .infinity, minHeight: 2, maxHeight: max(2, proxy.size.height * CGFloat(sample)))
                }
            }.frame(maxHeight: .infinity)
        }
    }
}

private extension TimeInterval {
    var formattedVoiceDuration: String {
        let value = max(0, Int(self.rounded(.down)))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

struct TranscriptMessageView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let message: ChatMessage
    let conversation: Conversation
    var inlineReferences: DirectMessageReferenceDirectory? = nil
    var referenceGeneration: UInt64 = 0
    var isFindMatch = false
    var isActiveFindMatch = false
    var isReplyJumpTarget = false
    let onJumpToMessage: (UUID) -> Void
    @State private var isHovered = false

    var body: some View {
        let _ = uiLocale.identifier
        let isUser = isLocalUser
        HStack(alignment: .bottom, spacing: 8) {
            if isUser { Spacer(minLength: 50) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 5) {
                if let source = message.mcpPromptSource {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                        Text(FiliconLocalization.string("MCP prompt message", language: uiLocale.identifier))
                        Text(FiliconLocalization.string(message.role == .assistant ? "Assistant" : "User", language: uiLocale.identifier))
                        Text(verbatim: "\(source.server) · \(source.account) · \(String(source.prompt.prefix(160)))")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption).foregroundStyle(FiliconTheme.textSecondary)
                    .accessibilityElement(children: .combine)
                }
                if let source = message.externalChannelSource {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "network")
                            Text(verbatim: source.senderName)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(verbatim: source.address)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(FiliconTheme.textSecondary)
                    .help(source.address)
                    .accessibilityElement(children: .combine)
                }
                if let source = message.agentMessageSource {
                    HStack(spacing: 6) {
                        if let profile = model.agents.first(where: { $0.id == source.authorAgentID }) {
                            AgentAvatarIcon(profile: profile, dimension: 22)
                            Text(verbatim: profile.name)
                        } else {
                            Image(systemName: "person.crop.circle")
                            Text(verbatim: source.authorAgentID.uuidString)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(FiliconTheme.textSecondary)
                }
                messageBubble
                if !message.reactions.isEmpty {
                    DirectReactionPills(reactions: message.reactions, authors: Dictionary(
                        model.agents.map { ("agent:\($0.id.uuidString)", $0.name) }, uniquingKeysWith: { first, _ in first })) { emoji in
                        model.toggleReaction(conversationID: conversation.id, messageID: message.id, emoji: emoji)
                    }
                }
                messageActions
            }
            if !isUser { Spacer(minLength: 50) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private var messageBubble: some View {
        messageBubbleContent.frame(maxWidth: 520, alignment: isLocalUser ? .trailing : .leading)
    }

    private var messageBubbleContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let replyID = message.replyToMessageID {
                let preview = ReplyPreviewPresentation.make(for: conversation.messages.first(where: { $0.id == replyID }))
                Button { onJumpToMessage(replyID) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: preview.symbolName).foregroundStyle(FiliconTheme.textTertiary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(preview.label).font(.caption2.bold()).foregroundStyle(FiliconTheme.textSecondary)
                            Text(verbatim: preview.detail).lineLimit(1).font(.caption).foregroundStyle(FiliconTheme.textTertiary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left").font(.caption2).foregroundStyle(FiliconTheme.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(l10n("Jump to replied message"))
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FiliconTheme.surfaceRaised.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
            }
            if !message.reasoningText.isEmpty {
                DisclosureGroup(l10n("Reasoning")) {
                    MarkdownText(source: message.reasoningText)
                        .foregroundStyle(FiliconTheme.textSecondary)
                        .padding(.top, 4)
                }
                .font(.callout)
            }
            if let peer = model.directPeerSecret(conversationID: conversation.id, messageID: message.id) {
                AgentPublishedResponses(publications: [peer.publication],
                    secretModel: { model.mailboxSecretCards[$0.id] },
                    secretEnabled: { model.canUseMailboxSecret(peer.incoming, publication: $0) })
            } else if let peer = model.directPeerQuestion(conversationID: conversation.id, messageID: message.id),
               let question = peer.publication.question {
                GroupQuestionCard(card: question,
                    enabled: model.canAnswerMailboxQuestion(peer.incoming, publication: peer.publication)) { answer in
                    Task { await model.answerMailboxQuestion(incomingID: peer.incoming.id, publicationID: peer.publication.id, answer: answer) }
                }
            } else if !message.text.isEmpty && !message.isAutomationActivityCardBody && !message.transcriptCards.contains(where: {
                $0.externalCursorReference?.summary == message.text || $0.directQuestion?.question.prompt == message.text
            }) {
                if isLocalUser {
                    Text(message.text).textSelection(.enabled)
                        .foregroundStyle(FiliconTheme.userBubbleText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    MarkdownText(source: message.text, messageReferences: referenceNavigation)
                        .foregroundStyle(FiliconTheme.textPrimary)
                }
            } else if message.reasoningText.isEmpty && message.toolActivities.isEmpty && message.transcriptCards.isEmpty
                        && message.attachments.isEmpty && message.remoteAttachment == nil && message.deliveryError?.isEmpty != false {
                Text(message.deliveryStatus == .failed ? l10n("No response was delivered.") : "…")
                    .foregroundStyle(FiliconTheme.textSecondary)
            }
            ForEach(message.toolActivities) { activity in
                ToolActivityRow(activity: activity)
            }
            ForEach(message.transcriptCards) { card in
                if case .notice(let notice) = card.payload, notice.mcpPromptSource != nil {
                    EmptyView() // The source is shown above the bubble, including the originating account.
                } else if let activity = model.conversationSpendGuardPresentation(id: conversation.id, messageID: message.id, card: card) {
                    ConversationAutomationSpendGuardCard(presentation: activity)
                } else if let secret = model.directSecretCard(conversationID: conversation.id, messageID: message.id, cardID: card.id) {
                    AgentSecretRequestCard(model: secret)
                        .disabled(model.isConversationWorking(conversation.id))
                } else if let question = model.directQuestionForDisplay(conversationID: conversation.id, messageID: message.id, cardID: card.id) {
                    GroupQuestionCard(card: question,
                        enabled: model.canAnswerDirectQuestion(conversationID: conversation.id, messageID: message.id, cardID: card.id)) { answer in
                        Task { await model.directQuestionAnswered(conversationID: conversation.id, messageID: message.id, cardID: card.id, answer: answer) }
                    }
                } else {
                    if let approval = model.directManagementApproval(card: card, conversationID: conversation.id) {
                        AgentManagementApprovalDetails(metadata: approval.action.context.metadata,
                            avatarPreview: model.avatarApprovalPreview(for: approval))
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 12))
                    }
                    if let image = model.directChannelImageApproval(card: card, conversationID: conversation.id) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n("Queue this message to an external channel?"))
                                .font(.callout.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            AgentMessageImagePreviewContent(image: image.metadata, preview: NSImage(data: image.data), expanded: true)
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("direct-channel-image-review")
                    }
                    if let images = model.directImageDelegationApproval(card: card, conversationID: conversation.id) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n("Forward these images to the recipient model?"))
                                .font(.callout.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            AgentMessageImagePreviews(images: images)
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(FiliconTheme.input, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("direct-agent-image-review")
                    }
                    TranscriptCardRow(card: card, onPreviewExternalAttachment: message.externalChannelPublication.flatMap {
                        model.externalChannelAttachmentPreviewAction(for: $0, at: .direct(conversationID: conversation.id, messageID: message.id))
                    }) { model.handleTranscriptCardIntent($0) }
                }
            }
            if let reference = message.remoteAttachment {
                RemoteAttachmentCard(reference: reference) { review in
                    try await model.previewRemoteAttachment(reference, at: .direct(conversation.id, message.id), approveRedirect: review)
                }
            }
            if let layout = message.imageGalleryLayout {
                OrderedImageGalleryView(layout: layout,
                    images: message.attachments.filter { $0.kind == .image }, remoteGallery: message.remoteImages,
                    onThumbnail: { reference, review in
                        try await model.remoteGalleryPreview(reference, at: .direct(conversation.id, message.id), approveRedirect: review)
                    })
            } else if let gallery = message.remoteImages {
                RemoteImageGalleryView(gallery: gallery, onThumbnail: { reference, review in
                    try await model.remoteGalleryPreview(reference, at: .direct(conversation.id, message.id), approveRedirect: review)
                })
            }
            let visibleAttachments = message.imageGalleryLayout == nil
                ? message.attachments : message.attachments.filter { $0.kind != .image }
            if !visibleAttachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(visibleAttachments) { attachment in
                            AttachmentCard(attachment: attachment,
                                isIncompatible: isLocalUser && !model.selectedModelAcceptsAttachment(attachment),
                                isOnUserBubble: isLocalUser)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            if message.deliveryStatus != .succeeded {
                HStack(spacing: 5) {
                    Label(statusLabel, systemImage: statusIcon)
                    Text(message.createdAt, style: .time)
                }
                .font(.caption2)
                .foregroundStyle(statusColor)
            }
            if let error = message.deliveryError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isLocalUser ? FiliconTheme.userBubble : FiliconTheme.incomingBubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            if isReplyJumpTarget {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(FiliconTheme.accent, lineWidth: 3)
            } else if isFindMatch {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(isActiveFindMatch ? Color.orange : Color.orange.opacity(0.35), lineWidth: isActiveFindMatch ? 3 : 1)
            }
        }
    }

    private var messageActions: some View {
        HStack(spacing: 3) {
            FiliconIconButton(label: l10n("Reply"), systemName: "arrowshape.turn.up.left", size: 25) { model.beginReply(to: message.id) }
            FiliconIconButton(label: l10n("Copy Message"), systemName: "doc.on.doc", size: 25) {
                TranscriptPasteboard.copy(TranscriptClipboardContent.messageText(message))
            }
            Menu {
                ForEach(["👍", "❤️", "😂", "🎉", "👀"], id: \.self) { emoji in
                    Button(emoji) { model.toggleReaction(messageID: message.id, emoji: emoji) }
                }
            } label: {
                Image(systemName: "face.smiling")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FiliconTheme.textTertiary)
                    .frame(width: 25, height: 25)
            }
            .menuStyle(.borderlessButton)
            if message.role == .assistant && message.agentMessageSource == nil && [.failed, .cancelled].contains(message.deliveryStatus) {
                FiliconIconButton(label: l10n("Resend"), systemName: "arrow.clockwise", size: 25) { model.resend(messageID: message.id) }
                    .disabled(model.isConversationWorking(conversation.id)
                        || model.isDirectMessageRecoveryPending(conversationID: conversation.id)
                        || model.selectedProviderCredentialIssue != nil)
                    .help(model.isDirectMessageRecoveryPending(conversationID: conversation.id)
                        ? l10n("The saved message is waiting for storage to recover. Try again shortly.") : l10n("Resend"))
            }
            Spacer(minLength: 3)
            FiliconIconButton(label: l10n("Delete"), systemName: "trash", size: 25, isDestructive: true) { model.deleteMessage(id: message.id) }
        }
        .opacity(isHovered || message.deliveryStatus != .succeeded ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityElement(children: .contain)
    }

    private var isLocalUser: Bool { message.role == .user && message.externalChannelSource == nil }
    private var roleLabel: String {
        message.externalChannelSource?.senderName ?? FiliconLocalization.string(message.role == .user ? "You" : message.role == .assistant ? "Assistant" : message.role.rawValue.capitalized)
    }
    private var referenceNavigation: RichMarkdownMessageReferences? {
        guard message.role == .assistant, let inlineReferences else { return nil }
        return .init(target: { url in
            guard let target = inlineReferences.target(for: url, from: message.id, in: conversation.id),
                  model.directMessageReferences(for: conversation.id, generation: referenceGeneration)?.target(
                    for: url, from: message.id, in: conversation.id) == target else { return nil }
            return target
        }, show: { id in
            // Recheck against current host state: a rendered link may outlive its target.
            guard referenceGeneration == model.directReferenceGeneration, model.selection == conversation.id,
                  let current = model.conversations.first(where: { $0.id == conversation.id }),
                  current.messages.contains(where: { $0.id == id }) else { return }
            onJumpToMessage(id)
        })
    }

    private var statusLabel: String { FiliconLocalization.string(message.deliveryStatus.rawValue.capitalized) }
    private var statusIcon: String {
        switch message.deliveryStatus {
        case .queued: "clock"
        case .streaming: "ellipsis"
        case .succeeded: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .cancelled: "stop.circle"
        }
    }
    private var statusColor: Color { message.deliveryStatus == .failed ? .red : .secondary }
}

struct DirectReactionPills: View {
    let reactions: [ChatReaction]
    let authors: [String: String]
    var onRemove: ((String) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 200), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(Array(Set(reactions)).sorted { ($0.actorID, $0.emoji) < ($1.actorID, $1.emoji) }, id: \.self) { reaction in
                let human = reaction.actorID == "local-user"
                let author = human ? l10n("You") : authors[reaction.actorID] ?? l10n("Agent")
                Group {
                    if human, let onRemove {
                        Button { onRemove(reaction.emoji) } label: { pill(reaction.emoji, author: author) }
                            .buttonStyle(.plain)
                    } else { pill(reaction.emoji, author: author) }
                }
                .accessibilityLabel(l10n("Reaction") + ": " + reaction.emoji + " · " + author)
                .accessibilityIdentifier("direct-reaction-\(reaction.actorID)-\(reaction.emoji)")
            }
        }
    }

    private func pill(_ emoji: String, author: String) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: emoji)
            Text(verbatim: author).lineLimit(2)
        }
        .font(.system(size: 11)).foregroundStyle(FiliconTheme.textSecondary)
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(FiliconTheme.input, in: Capsule())
    }
}

struct MarkdownText: View {
    @Environment(\.locale) private var uiLocale
    let source: String
    var messageReferences: RichMarkdownMessageReferences? = nil
    var body: some View {
        let _ = uiLocale.identifier
        RichMarkdownView.transcript(source: source, messageReferences: messageReferences, openLink: TranscriptSafeLinkOpener.open)
    }
}

private struct ToolActivityRow: View {
    @Environment(\.locale) private var uiLocale
    let activity: ToolActivity
    private var presentation: ToolCardPresentation { ToolCardClassifier.presentation(for: activity) }
    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(presentation.fields.enumerated()), id: \.offset) { _, field in
                    HStack(alignment: .firstTextBaseline) {
                        Text(field.label).font(.caption.bold()).foregroundStyle(.secondary)
                        Text(field.value).font(.caption).textSelection(.enabled)
                    }
                }
                ForEach(presentation.links, id: \.absoluteString) { url in
                    Button { _ = TranscriptSafeLinkOpener.open(url) } label: {
                        Label(url.absoluteString, systemImage: "arrow.up.right.square")
                            .lineLimit(1)
                    }
                    .buttonStyle(.link)
                }
                if !presentation.redactedArguments.isEmpty {
                    Text(l10n("Arguments")).font(.caption.bold())
                    Text(presentation.redactedArguments).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if let result = presentation.redactedResult, !result.isEmpty {
                    Text(l10n("Result")).font(.caption.bold())
                    Text(result).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }.padding(.top, 5)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: presentation.symbolName)
                VStack(alignment: .leading, spacing: 1) {
                    Text(presentation.title)
                    Text("\(activity.name.rawValue) · \(presentation.subtitle)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if activity.status == .running { ProgressView().controlSize(.small) }
                else { Image(systemName: icon) }
            }
                .foregroundStyle(activity.status == .failed ? .red : .secondary)
        }
        .font(.callout).padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }
    private var icon: String {
        switch activity.status { case .running: "gearshape.2"; case .succeeded: "checkmark.circle"; case .failed: "xmark.circle" }
    }
}

private struct TranscriptCodeBlock: View {
    @Environment(\.locale) private var uiLocale
    let language: String?
    let source: String
    @State private var copied = false

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language?.isEmpty == false ? language! : l10n("Code"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    TranscriptPasteboard.copy(source)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? l10n("Copied") : l10n("Copy Code"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.plain).controlSize(.small)
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            Divider()
            ScrollView(.horizontal) {
                Text(source)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(9)
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.secondary.opacity(0.18)))
    }
}

private enum TranscriptPasteboard {
    static func copy(_ value: String) {
        guard !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

private enum TranscriptSafeLinkOpener {
    @discardableResult
    static func open(_ url: URL) -> Bool {
        guard case .allowed(let safeURL) = TranscriptLinkPolicy.decision(for: url) else {
            NSSound.beep()
            return false
        }
        return NSWorkspace.shared.open(safeURL)
    }
}

private struct AttachmentCard: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let attachment: AttachmentMetadata
    var isInvalid = false
    var isIncompatible = false
    var isOnUserBubble = false
    var body: some View {
        let _ = uiLocale.identifier
        let detailColor = isOnUserBubble ? FiliconTheme.userBubbleText.opacity(0.8) : FiliconTheme.textSecondary
        let cardBackground = isOnUserBubble ? AnyShapeStyle(FiliconTheme.userBubbleText.opacity(0.14)) : AnyShapeStyle(.quaternary)
        Button { model.openAttachment(attachment) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename).lineLimit(1)
                    if let alt = attachment.altText {
                        Text(verbatim: alt).font(.caption).foregroundStyle(detailColor).lineLimit(2)
                    }
                    if isInvalid {
                        Text(l10n("File unavailable. Remove or repair it.")).font(.caption).foregroundStyle(.red)
                    } else if isIncompatible {
                        Text(l10n("Unsupported by this model or provider")).font(.caption).foregroundStyle(FiliconTheme.warning)
                    }
                    Text(ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file)).font(.caption).foregroundStyle(detailColor)
                }
            }
            .foregroundStyle(isOnUserBubble ? FiliconTheme.userBubbleText : FiliconTheme.textPrimary)
            .padding(8)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(isInvalid)
            .help(isInvalid ? l10n("File unavailable. Remove or repair it.") : (attachment.altText ?? l10n("Preview attachment")))
    }
    private var icon: String { switch attachment.kind { case .image: "photo"; case .video: "film"; case .audio: "waveform"; case .document: "doc"; case .other: "paperclip" } }
}

private struct SearchWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @FocusState private var searchFieldFocused: Bool

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                scopePicker.pickerStyle(.segmented).fixedSize()
                scopePicker.pickerStyle(.menu)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(searchPlaceholder, text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .focused($searchFieldFocused)
                    .onSubmit(model.search)
                    .accessibilityIdentifier("global-search-field")
                if !model.searchQuery.isEmpty {
                    Button {
                        model.searchQuery = ""
                        searchFieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(l10n("Clear"))
                    .accessibilityLabel(l10n("Clear"))
                    .accessibilityIdentifier("global-search-clear")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 8))
            searchContent
        }
        .padding()
        .navigationTitle(l10n("Search"))
        .task(id: model.globalSearchFocusRequestID) {
            await Task.yield()
            searchFieldFocused = true
        }
    }

    private var scopePicker: some View {
        Picker(l10n("Search scope"), selection: $model.globalSearchTab) {
            ForEach(GlobalSearchTab.allCases) { tab in Text(FiliconLocalization.string(tab.rawValue)).tag(tab) }
        }
        .labelsHidden()
        .accessibilityIdentifier("global-search-scope")
    }

    private var searchPlaceholder: String {
        switch model.globalSearchTab {
        case .conversations: l10n("Conversation title or text")
        case .messages: l10n("Words in messages")
        case .files: l10n("File name or type (leave empty for recent)")
        }
    }

    @ViewBuilder private var searchContent: some View {
        switch model.globalSearchState {
        case .idle:
            ContentUnavailableView(
                model.globalSearchTab == .files ? l10n("Recent files") : l10n("Start searching"),
                systemImage: "magnifyingglass",
                description: Text(model.globalSearchTab == .files ? l10n("Recent attachments appear automatically.") : l10n("Enter a search above."))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { if model.globalSearchTab == .files { await model.performGlobalSearch() } }
        case .loading:
            ProgressView(l10n("Searching…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            Group {
                if model.globalSearchTab == .files, model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView(l10n("No recent files"), systemImage: "paperclip")
                } else {
                    ContentUnavailableView.search(text: model.searchQuery)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            searchUnavailable(title: l10n("Search failed"), message: message, symbol: "exclamationmark.triangle")
        case .unavailable(let message):
            searchUnavailable(title: l10n("Search unavailable"), message: message, symbol: "externaldrive.badge.exclamationmark")
        case .results:
            resultsList
        }
    }

    @ViewBuilder private var resultsList: some View {
        switch model.globalSearchTab {
        case .conversations:
            List(model.searchResults) { conversation in
                Button { model.openSearchResult(conversation) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.conversationTitle(for: conversation.id, fallback: conversation.title))
                        Text(conversation.updatedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        case .messages:
            List(model.globalMessageSearchResults, id: \.self) { hit in
                Button { Task { await model.openGlobalMessageSearchHit(hit) } } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(model.conversationTitle(for: hit.conversationID, fallback: hit.conversationTitle)).fontWeight(.semibold)
                            Spacer()
                            Text(hit.timestamp, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(hit.snippet).lineLimit(3).foregroundStyle(.primary)
                        Text(hit.role == .user ? l10n("You") : FiliconLocalization.string(hit.role.rawValue.capitalized))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        case .files:
            List(model.globalMediaSearchResults, id: \.self) { hit in
                Button { Task { await model.openGlobalMediaSearchHit(hit) } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: searchFileIcon(hit.kind)).frame(width: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(hit.name).fontWeight(.semibold)
                            Text("\(model.conversationTitle(for: hit.conversationID, fallback: hit.conversationTitle)) · \(hit.mimeType)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Text(hit.timestamp, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private func searchUnavailable(title: String, message: String, symbol: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(FiliconLocalization.message(message))
        } actions: {
            Button(l10n("Try Again")) { model.search() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func searchFileIcon(_ kind: AttachmentKind) -> String {
        switch kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document: "doc"
        case .other: "paperclip"
        }
    }
}

private struct AgentWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    var body: some View {
        let _ = uiLocale.identifier
        AgentsWorkspaceScreen()
    }
}


struct RoutineAutomationWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var agentID: UUID?
    @State private var name = ""
    @State private var prompt = ""
    @State private var listeners = [AutomationListenerDraft()]
    @State private var editSession: RoutineEditSession?
    @State private var groupSessionEdit: RoutineGroupSessionEdit?
    @State private var directSessionEdit: RoutineDirectSessionEdit?
    @State private var pendingDeletion: Automation?
    @State private var confirmingDeletion = false
    @State private var archivedRunLimit = 50
    var body: some View {
        let _ = uiLocale.identifier
        Form {
            Section(l10n("New routine")) {
                Picker(l10n("Agent"), selection: $agentID) { Text(l10n("Choose…")).tag(nil as UUID?); ForEach(model.agents.filter { $0.archivedAt == nil }) { Text($0.name).tag(Optional($0.id)) } }
                TextField(l10n("Name"), text: $name); TextField(l10n("Instruction"), text: $prompt, axis: .vertical).lineLimit(2...5)
                ForEach($listeners) { $listener in
                    AutomationListenerEditor(listener: $listener, canRemove: listeners.count > 1,
                        remove: { listeners.removeAll { $0.id == listener.id } }, slackAgentID: agentID)
                }
                HStack {
                    Button(l10n("Add listener")) { listeners.append(AutomationListenerDraft()) }
                        .disabled(listeners.count >= AutomationService.maximumListeners)
                    Text("\(listeners.count)/\(AutomationService.maximumListeners)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(l10n("Create"), action: create)
                        .disabled(agentID == nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || listeners.contains { $0.validationMessage != nil })
                }
                Text(l10n("Multiple listeners are OR-combined. Schedules support five-field cron, aliases, @every, and IANA time zones; connector filters must be a JSON object."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.automationWakes.isEmpty {
                Section(l10n("Pending results")) {
                    ForEach(model.automationWakes) { wake in
                        HStack {
                            Label(wake.detail.isEmpty ? FiliconLocalization.string(wake.status.rawValue.capitalized) : FiliconLocalization.message(wake.detail), systemImage: wake.status == .ok ? "checkmark.circle" : "exclamationmark.circle")
                                .lineLimit(2)
                            Spacer()
                            Text(wake.createdAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                            Button(l10n("Acknowledge")) { Task { await model.acknowledgeAutomationWake(id: wake.id) } }
                        }
                    }
                }
            }
            if !model.automationSpendGuardPrompts.isEmpty {
                Section(l10n("Automation activity check")) {
                    ForEach(model.automationSpendGuardPrompts) { prompt in
                        AutomationSpendGuardCard(prompt: prompt,
                            isAnswering: model.answeringAutomationSpendGuardIDs.contains(prompt.id)) { answer in
                            await model.answerAutomationSpendGuard(answer, prompt: prompt)
                        }
                    }
                }
            }
            AutomationIngressSettingsView()
            Section(l10n("Routines")) {
                ForEach(model.automations) { automation in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(automation.prompt).textSelection(.enabled)
                            Button(l10n("Mark as read")) { markRead(automation) }
                            VStack(alignment: .leading, spacing: 8) {
                                Button(l10n("Background group session")) {
                                    groupSessionEdit = model.beginRoutineGroupSessionEdit(automation)
                                }
                                .disabled(model.automationDirectBindings.contains { $0.automationID == automation.id })
                                Button(l10n("Background agent session")) {
                                    directSessionEdit = model.beginRoutineDirectSessionEdit(automation)
                                }
                                .disabled(model.automationGroupBindings.contains { $0.automationID == automation.id })
                                if let binding = model.automationGroupBindings.first(where: {
                                    $0.automationID == automation.id && $0.accountID == (model.settings.accountScope ?? "local")
                                }) {
                                    Text(binding.groupName).font(.caption)
                                    HStack {
                                        Button(l10n("Open group")) {
                                            model.selectGroup(id: binding.groupID)
                                        }
                                        Button(l10n("Revoke group session"), role: .destructive) {
                                            Task { await model.revokeRoutineGroupSession(binding) }
                                        }
                                    }
                                } else if let binding = model.automationDirectBindings.first(where: {
                                    $0.automationID == automation.id && $0.accountID == (model.settings.accountScope ?? "local")
                                }) {
                                    Text(binding.conversationTitle).font(.caption)
                                    HStack {
                                        Button(l10n("Open conversation")) { model.selectRoute(.conversation(binding.conversationID)) }
                                        Button(l10n("Revoke agent session"), role: .destructive) {
                                            Task { await model.revokeRoutineDirectSession(binding) }
                                        }
                                    }
                                } else if model.automationGroupBindings.contains(where: { $0.automationID == automation.id })
                                    || model.automationDirectBindings.contains(where: { $0.automationID == automation.id }) {
                                    Text(l10n("A background session belongs to another account. Revoke it in that account before switching session type."))
                                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                } else {
                                    Text(l10n("Text-only · no background session consent")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let runs = model.automationHistory[automation.id], !runs.isEmpty {
                                Text(l10n("Recent runs")).font(.caption.bold())
                                ForEach(runs) { run in
                                    RoutineRunRow(run: run)
                                }
                            } else {
                                Text(l10n("No runs yet")).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.top, 6)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(automation.name)
                                Text("\(triggerSummary(automation.trigger)) · \(automation.nextRunAt.map { "Next \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Event-based or paused")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle(l10n("Enabled"), isOn: Binding(get: { automation.enabled }, set: { value in Task { await model.setAutomationEnabled(id: automation.id, enabled: value) } })).labelsHidden()
                            Button(l10n("Edit")) { editSession = model.beginAutomationEdit(automation) }
                            Button(l10n("Run Now")) { Task { await model.runAutomationNow(id: automation.id) } }
                            Button(l10n("Delete"), role: .destructive) {
                                pendingDeletion = automation
                                confirmingDeletion = true
                            }
                        }
                    }
                }
            }
            if !model.archivedAutomationRuns.isEmpty {
                Section(l10n("Routine run history")) {
                    DisclosureGroup(l10n("Deleted routine runs")) {
                        ForEach(model.archivedAutomationRuns.prefix(archivedRunLimit)) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.routineName.isEmpty ? l10n("Routine") : entry.routineName).font(.callout.weight(.medium))
                                if let agent = model.agents.first(where: { $0.id == entry.agentID }) {
                                    Text(agent.name).font(.caption).foregroundStyle(.secondary)
                                }
                                RoutineRunRow(run: entry.run)
                            }
                        }
                        if model.archivedAutomationRuns.count > archivedRunLimit {
                            Button(l10n("Show more runs")) { archivedRunLimit += 50 }
                        }
                    }
                }
            }
        }.formStyle(.grouped).navigationTitle(l10n("Automations"))
            .task { await model.reloadAutomationDetails() }
            .alert(l10n("Delete this routine?"), isPresented: $confirmingDeletion, presenting: pendingDeletion) { automation in
                Button(l10n("Delete"), role: .destructive) { Task { await model.deleteAutomation(automation) } }
                Button(l10n("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(l10n("Deleting the routine removes its future triggers and keeps its recorded runs in history."))
            }
            .onChange(of: model.settings.accountScope) { _, _ in
                pendingDeletion = nil
                confirmingDeletion = false
                archivedRunLimit = 50
            }
            .sheet(item: $editSession) { session in
                RoutineAutomationEditView(session: session)
                    .environmentObject(model)
            }
            .sheet(item: $groupSessionEdit) { edit in
                RoutineGroupSessionView(edit: edit).environmentObject(model)
            }
            .sheet(item: $directSessionEdit) { edit in
                RoutineDirectSessionView(edit: edit).environmentObject(model)
            }
    }

    private func create() {
        guard let agentID else { return }
        do {
            let triggers = try listeners.map { try $0.trigger }
            let trigger: AutomationTrigger = triggers.count == 1 ? triggers[0] : .anyOf(triggers)
            let values = (name, prompt, trigger)
            name = ""; prompt = ""; listeners = [AutomationListenerDraft()]
            Task { await model.createAutomation(agentID: agentID, name: values.0, prompt: values.1, trigger: values.2) }
        } catch { model.errorMessage = error.localizedDescription }
    }

    private func markRead(_ automation: Automation) {
        guard let context = model.beginAutomationAgentRead(id: automation.agentID) else { return }
        Task { await model.markAutomationAgentViewed(context) }
    }

    private func triggerSummary(_ trigger: AutomationTrigger) -> String {
        switch trigger {
        case .cron(let expression, let zone): "\(expression) · \(zone ?? "system time")"
        case .event(let value): l10n("\(value.kind) connector event")
        case .platform(let value): value.platform
        case .anyOf(let values): l10n("\(values.count) listeners")
        case .unknown(let kind, _): l10n("Unavailable: \(kind)")
        }
    }
}

private struct RoutineRunRow: View {
    @Environment(\.locale) private var uiLocale
    let run: AutomationRun

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(FiliconLocalization.string(run.status.rawValue.capitalized, language: uiLocale.identifier), systemImage: statusIcon)
                Text(FiliconLocalization.string(run.trigger.rawValue.capitalized, language: uiLocale.identifier))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(run.startedAt, format: .dateTime.year().month().day().hour().minute())
                    .foregroundStyle(.secondary)
            }
            if let detail = run.detail, !detail.isEmpty {
                Text(FiliconLocalization.string(detail, language: uiLocale.identifier))
                    .foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.caption)
    }

    private var statusIcon: String {
        switch run.status {
        case .ok: "checkmark.circle"
        case .running: "clock"
        case .cancelled: "xmark.circle"
        case .interrupted, .error: "exclamationmark.circle"
        }
    }
}

@MainActor
struct ConversationAutomationSpendGuardCard: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let presentation: ConversationAutomationSpendGuardPresentation

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 6) {
            Label(l10n("Automation activity check"), systemImage: "clock.badge.exclamationmark")
                .font(.subheadline.weight(.semibold)).foregroundStyle(FiliconTheme.textSecondary)
            AutomationSpendGuardCard(prompt: presentation.prompt,
                isAnswering: model.answeringAutomationSpendGuardIDs.contains(presentation.prompt.id)) { answer in
                await model.answerConversationSpendGuard(answer, presentation: presentation)
            }
        }
        .padding(14)
        .foregroundStyle(FiliconTheme.textPrimary)
        .background(FiliconTheme.incomingBubble, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(FiliconTheme.border, lineWidth: 0.8))
        .accessibilityIdentifier("conversation-automation-spend-guard-\(presentation.prompt.id)")
    }
}

@MainActor
struct AutomationSpendGuardCard: View {
    @Environment(\.locale) private var uiLocale
    let prompt: AutomationSpendGuardPrompt
    var isAnswering = false
    let onAnswer: (SpendGuardAnswer) async -> Void
    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 10) {
            Text(prompt.agentName).font(.headline).fixedSize(horizontal: false, vertical: true)
            Text(l10n("This check affects only \(prompt.agentName)'s individual routines; reviewed group sessions are excluded."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(prompt.isPaused ? l10n("Automations were paused after prolonged unviewed activity.")
                 : l10n("Automations have continued while you were away. Keep them running or pause them."))
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { choices }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { choices }
            }
            .disabled(isAnswering)
            Text(l10n("Keep running or Resume postpones the next activity check for 30 days; it does not run missed tasks."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(l10n("Never ask disables this check only for this agent."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 6)
    }
    @ViewBuilder private var choices: some View {
        if prompt.isPaused {
            choice(.resume, title: l10n("Resume"))
            choice(.stayPaused, title: l10n("Stay paused"))
        } else {
            choice(.keep, title: l10n("Keep running"))
            choice(.pause, title: l10n("Pause"), role: .destructive)
            choice(.neverAsk, title: l10n("Never ask"))
        }
    }
    private func choice(_ answer: SpendGuardAnswer, title: String, role: ButtonRole? = nil) -> some View {
        Button(title, role: role) { Task { await answerSelected(answer) } }
            .accessibilityIdentifier("automation-spend-guard-\(answer.rawValue)")
    }
    private func answerSelected(_ answer: SpendGuardAnswer) async { await onAnswer(answer) }
}

struct RoutineEditSession: Identifiable {
    let id = UUID()
    let automation: Automation
    let lifetime = AutomationStateChangeLifetime()
}

struct RoutineEditDraft: Equatable {
    let original: Automation
    private let initialListeners: [AutomationListenerDraft]?
    private let originalMembers: [AutomationTrigger]
    var name: String
    var prompt: String
    var listeners: [AutomationListenerDraft]
    static let editableKinds: [AutomationListenerKind] = [.schedule, .connector, .github, .slack, .teams, .linear, .sentry, .pagerDuty]

    init(_ automation: Automation) {
        original = automation; name = automation.name; prompt = automation.prompt
        let triggers: [AutomationTrigger]
        if case .anyOf(let members) = automation.trigger { triggers = members } else { triggers = [automation.trigger] }
        originalMembers = triggers
        let drafts = triggers.compactMap(Self.listener)
        initialListeners = (try? automation.trigger.validateForManualEditing()) != nil && drafts.count == triggers.count ? drafts : nil
        listeners = initialListeners ?? []
    }

    var canEditConditions: Bool { initialListeners != nil }
    var hasChanges: Bool { name != original.name || prompt != original.prompt || listeners != (initialListeners ?? []) }
    var validationMessage: String? {
        if listeners.contains(where: \.needsSlackConversationLookup) {
            return "Find a Slack channel to use its conversation ID."
        }
        do { _ = try change; return nil } catch { return error.localizedDescription }
    }
    var change: AutomationStateChange {
        get throws {
            var proposed = original
            proposed.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            proposed.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !proposed.name.isEmpty, proposed.name.count <= 80,
                  !proposed.prompt.isEmpty, proposed.prompt.count <= 32_000 else { throw AutomationEditError.invalidText }
            if let initialListeners, listeners != initialListeners {
                guard !listeners.isEmpty, listeners.count <= AutomationService.maximumListeners else {
                    throw AutomationServiceError.listenerLimit
                }
                let members = try listeners.map { listener in
                    if let index = initialListeners.firstIndex(of: listener) { return originalMembers[index] }
                    return try listener.trigger
                }
                proposed.trigger = members.count == 1 ? members[0] : .anyOf(members)
                try proposed.trigger.validateForManualEditing()
            } else if initialListeners == nil, !listeners.isEmpty {
                throw AutomationEditError.unsupportedTrigger
            }
            // Untouched triggers, including nil time zones and old formats,
            // stay byte-for-byte equivalent at the Codable value boundary.
            return .init(operation: .update, automation: proposed, previous: original)
        }
    }

    private static func listener(_ trigger: AutomationTrigger) -> AutomationListenerDraft? {
        var draft = AutomationListenerDraft()
        switch trigger {
        case .cron(let expression, let zone):
            draft.kind = .schedule; draft.primary = expression; draft.secondary = zone ?? ""
        case .event(let value):
            guard let filters = String(data: value.filtersJSON, encoding: .utf8) else { return nil }
            draft.kind = .connector; draft.primary = value.connectorID.uuidString
            draft.secondary = value.kind; draft.filtersJSON = filters
        case .platform(.github(let value)):
            draft.kind = .github; draft.primary = value.repo
            draft.secondary = value.events.sorted().joined(separator: ", ")
            draft.tertiary = value.ciBranch ?? ""; draft.quaternary = value.userAllowlist.joined(separator: ", ")
        case .platform(.slack(let value)):
            draft.kind = .slack; draft.primary = value.channel
            switch value.match {
            case .mention: draft.secondary = "mention"
            case .message: draft.secondary = "message"
            case .keyword(let keyword): draft.secondary = "keyword"; draft.tertiary = keyword
            case .reaction(let emoji, _): draft.secondary = "reaction"; draft.slackEmoji = emoji.joined(separator: ", ")
            }
        case .platform(.linear(let value)):
            draft.kind = .linear; draft.primary = value.event
            draft.secondary = value.primaryIDs.sorted().joined(separator: ", ")
            draft.tertiary = value.secondaryIDs.sorted().joined(separator: ", ")
            draft.statusIDs = value.statusIDs.sorted().joined(separator: ", ")
            draft.cycleIDs = value.cycleIDs.sorted().joined(separator: ", ")
        case .platform(.microsoftTeams(let value)):
            draft.kind = .teams; draft.primary = value.tenantID
            draft.secondary = value.teamIDs.sorted().joined(separator: ", ")
            draft.tertiary = value.channelIDs.sorted().joined(separator: ", ")
            draft.quaternary = value.messageContains ?? ""
        case .platform(.sentry(let value)), .platform(.pagerDuty(let value)):
            if case .platform(.sentry) = trigger { draft.kind = .sentry } else { draft.kind = .pagerDuty }
            draft.primary = value.event; draft.secondary = value.primaryIDs.sorted().joined(separator: ", ")
        default: return nil
        }
        return draft
    }
}

struct RoutineAutomationEditFields: View {
    @Environment(\.locale) private var uiLocale
    @Binding var draft: RoutineEditDraft
    static let preservationNotice = "Saving keeps the owner, enabled state, spend protection and run history. It does not run the routine now. Changed schedules restart from save time; already queued events may match new conditions and incur model costs."

    var body: some View {
        Form {
            Section {
                TextField(FiliconLocalization.string("Name", language: uiLocale.identifier), text: $draft.name)
                TextField(FiliconLocalization.string("Instruction", language: uiLocale.identifier), text: $draft.prompt, axis: .vertical)
                    .lineLimit(4...8)
            }
            Section(FiliconLocalization.string("Routine conditions", language: uiLocale.identifier)) {
                if draft.canEditConditions {
                    ForEach($draft.listeners) { $listener in
                        AutomationListenerEditor(listener: $listener, canRemove: draft.listeners.count > 1,
                            remove: { draft.listeners.removeAll { $0.id == listener.id } },
                            allowedKinds: RoutineEditDraft.editableKinds, slackAgentID: draft.original.agentID)
                    }
                    Button(FiliconLocalization.string("Add listener", language: uiLocale.identifier)) { draft.listeners.append(AutomationListenerDraft()) }
                        .disabled(draft.listeners.count >= AutomationService.maximumListeners)
                    Text(FiliconLocalization.string("Any one matching condition can trigger this routine.", language: uiLocale.identifier))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(FiliconLocalization.string(AutomationEditError.unsupportedTrigger.rawValue, language: uiLocale.identifier))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text((try? AutomationStateChange(operation: .update, automation: draft.original).triggerJSON) ?? "")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
            Section {
                Text(FiliconLocalization.string(Self.preservationNotice, language: uiLocale.identifier))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let message = draft.validationMessage {
                    Text(FiliconLocalization.string(message, language: uiLocale.identifier))
                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.formStyle(.grouped)
    }
}

struct RoutineAutomationEditView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var uiLocale
    let session: RoutineEditSession
    @State private var draft: RoutineEditDraft
    @State private var isSaving = false
    @State private var saveError: String?

    init(session: RoutineEditSession) {
        self.session = session
        _draft = State(initialValue: RoutineEditDraft(session.automation))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(FiliconLocalization.string("Edit routine", language: uiLocale.identifier)).font(.title2.bold())
            Text(model.agents.first { $0.id == session.automation.agentID }?.name ?? session.automation.agentID.uuidString)
                .font(.caption).foregroundStyle(.secondary)
            RoutineAutomationEditFields(draft: $draft).disabled(isSaving)
            if let saveError {
                Text(FiliconLocalization.string(saveError, language: uiLocale.identifier))
                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(FiliconLocalization.string("Cancel", language: uiLocale.identifier), action: cancelButtonTapped)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(FiliconLocalization.string(isSaving ? "Saving…" : "Save", language: uiLocale.identifier)) { Task { await saveButtonTapped() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving || !draft.hasChanges || draft.validationMessage != nil)
            }
        }.padding(20).frame(width: 650, height: 720)
            .background(Color(nsColor: .windowBackgroundColor))
            .onDisappear { model.endAutomationEdit(session) }
            .onChange(of: draft) { _, _ in saveError = nil }
    }
    private func saveButtonTapped() async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do { try await model.saveAutomationEdit(session, draft: draft); dismiss() }
        catch is CancellationError { saveError = AutomationEditError.unavailable.rawValue }
        catch { saveError = error.localizedDescription }
    }
    private func cancelButtonTapped() {
        model.endAutomationEdit(session)
        dismiss()
    }
}

struct TeamsRoutineAvailabilityNotice: View {
    @Environment(\.locale) private var uiLocale
    nonisolated static let message = "Teams ingress supports outgoing channel messages with an explicit text filter. Graph team UUIDs require aadGroupId; Bot team IDs are separate. Restricted events require a signed Teams route and a Microsoft account linked to the current Filicon account. Only messages from that user can run; root-post classification is unavailable. Saving installs no webhook or login."

    var body: some View {
        Text(FiliconLocalization.string(Self.message, language: uiLocale.identifier))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

enum AutomationListenerKind: String, CaseIterable, Identifiable {
    case schedule = "Schedule"
    case connector = "Connector event"
    case slack = "Slack"
    case github = "GitHub"
    case teams = "Microsoft Teams"
    case linear = "Linear"
    case sentry = "Sentry"
    case pagerDuty = "PagerDuty"
    var id: String { rawValue }

    func label(language: String) -> String {
        switch self {
        case .schedule, .connector: FiliconLocalization.string(rawValue, language: language)
        default: rawValue // Platform names are brands, e.g. Linear, not "linear" geometry.
        }
    }

    var events: [AutomationListenerEvent] {
        switch self {
        case .linear: [.issueCreated, .statusChanged, .endOfCycle]
        case .sentry: [.issueCreated, .issueResolved, .issueAssigned, .issueArchived, .issueUnresolved, .issueAny]
        case .pagerDuty: [.incidentTriggered, .incidentAcknowledged, .incidentResolved, .incidentEscalated, .incidentAny]
        default: []
        }
    }
}

enum AutomationListenerEvent: String, CaseIterable, Identifiable {
    case issueCreated, statusChanged, endOfCycle
    case issueResolved, issueAssigned, issueArchived, issueUnresolved, issueAny
    case incidentTriggered, incidentAcknowledged, incidentResolved, incidentEscalated, incidentAny
    var id: String { rawValue }
    var label: String {
        switch self {
        case .issueCreated: "Issue created"
        case .statusChanged: "Issue status changed"
        case .endOfCycle: "Cycle completed"
        case .issueResolved: "Issue resolved"
        case .issueAssigned: "Issue assigned"
        case .issueArchived: "Issue archived"
        case .issueUnresolved: "Issue reopened"
        case .issueAny: "Any supported issue event"
        case .incidentTriggered: "Incident triggered"
        case .incidentAcknowledged: "Incident acknowledged"
        case .incidentResolved: "Incident resolved"
        case .incidentEscalated: "Incident escalated"
        case .incidentAny: "Any supported incident event"
        }
    }
}

enum GitHubRoutineEvent: String, CaseIterable, Identifiable {
    case prOpened = "pr-opened", prPushed = "pr-pushed", prMerged = "pr-merged"
    case reviewRequested = "review-requested", reviewApproved = "review-approved"
    case reviewChangesRequested = "review-changes-requested", reviewCommented = "review-commented"
    case prComment = "pr-comment", inlineReviewComment = "inline-review-comment"
    case reviewThreadResolved = "review-thread-resolved", reviewThreadUnresolved = "review-thread-unresolved"
    case issueAssigned = "issue-assigned", ciPassed = "ci-passed", ciFailed = "ci-failed"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .prOpened: "Pull request opened"
        case .prPushed: "Pull request updated"
        case .prMerged: "Pull request merged"
        case .reviewRequested: "Review requested"
        case .reviewApproved: "Review approved"
        case .reviewChangesRequested: "Review changes requested"
        case .reviewCommented: "Review submitted with comments"
        case .prComment: "Pull request comment"
        case .inlineReviewComment: "Inline review comment"
        case .reviewThreadResolved: "Review thread resolved"
        case .reviewThreadUnresolved: "Review thread reopened"
        case .issueAssigned: "GitHub issue assigned"
        case .ciPassed: "CI passed"
        case .ciFailed: "CI failed"
        }
    }
}

struct AutomationListenerDraft: Identifiable, Equatable {
    var id = UUID()
    var kind: AutomationListenerKind = .schedule
    var primary = "@daily"
    var secondary = ""
    var tertiary = ""
    var quaternary = ""
    var filtersJSON = "{}"
    var statusIDs = ""
    var cycleIDs = ""
    var slackEmoji = ""

    var needsSlackConversationLookup: Bool {
        kind == .slack && primary.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")
    }

    // Binding's dynamic-member lookup reaches this value subscript. Keep raw
    // unknown tokens so a checkbox cannot silently repair a malformed draft.
    subscript(gitHubEvent event: GitHubRoutineEvent) -> Bool {
        get { secondary.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == event.rawValue } }
        set {
            var tokens = secondary.isEmpty ? [] : secondary.components(separatedBy: ",")
            tokens.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == event.rawValue }
            if newValue { tokens.append(event.rawValue) }
            secondary = tokens.joined(separator: ",")
        }
    }

    static func defaults(for kind: AutomationListenerKind, id: UUID) -> Self {
        var value = Self(id: id, kind: kind)
        switch kind {
        case .schedule: value.primary = "@daily"
        case .connector, .teams: value.primary = ""
        case .slack: value.primary = "*"; value.secondary = "mention"
        case .github: value.primary = ""; value.secondary = "pr-opened,pr-pushed"
        case .linear, .sentry: value.primary = "issueCreated"
        case .pagerDuty: value.primary = "incidentTriggered"
        }
        return value
    }

    var validationMessage: String? {
        guard !kind.events.isEmpty || [.github, .slack, .connector, .teams].contains(kind) else { return nil }
        do { _ = try trigger; return nil }
        catch { return error.localizedDescription }
    }

    // Validate the raw list before deduplication. Empty comma segments must not
    // quietly erase a restriction, and duplicate IDs still count toward 50.
    private func ids(_ text: String, limit: Int = 50, error: any Error,
                     normalize: (String) -> String?) throws -> Set<String> {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count <= limit else { throw error }
        return try Set(parts.map { part in
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = normalize(token) else { throw error }
            return value
        })
    }

    private func linearIDs(_ text: String) throws -> Set<String> {
        try ids(text, error: AutomationStateChangeError.invalidLinearTrigger) { token in
            guard token.count == 36, let id = UUID(uuidString: token) else { return nil }
            return id.uuidString.lowercased()
        }
    }

    private func githubTrigger() throws -> AutomationTrigger {
        let error = AutomationStateChangeError.invalidGitHubTrigger
        let events = try ids(secondary, limit: 14, error: error) { GitHubAutomationTrigger.knownEvents.contains($0) ? $0 : nil }
        let users = try ids(quaternary, error: error) { token in
            let login = token.drop(while: { $0 == "@" }).lowercased()
            return login.isEmpty ? nil : login
        }.sorted()
        let repo = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let branch = tertiary.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: GitHubAutomationTrigger
        do { value = try .init(repo: repo, events: events.sorted(), ciBranch: branch.isEmpty ? nil : branch, userAllowlist: users) }
        catch { throw AutomationStateChangeError.invalidGitHubTrigger }
        guard value.events == events, value.userAllowlist == users,
              value.ciBranch == (branch.isEmpty ? nil : branch) else { throw error }
        try value.validateForAgentWrite()
        return .platform(.github(value))
    }

    private func slackTrigger() throws -> AutomationTrigger {
        let error = AutomationStateChangeError.invalidSlackTrigger
        let channel = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = tertiary.trimmingCharacters(in: .whitespacesAndNewlines)
        let emojiText = slackEmoji.trimmingCharacters(in: .whitespacesAndNewlines)
        let match: SlackMatch
        switch secondary {
        case "mention", "message":
            guard keyword.isEmpty, emojiText.isEmpty else { throw error }
            match = secondary == "mention" ? .mention : .message
        case "keyword":
            guard emojiText.isEmpty else { throw error }
            match = .keyword(keyword)
        case "reaction":
            guard keyword.isEmpty else { throw error }
            let emoji = try ids(emojiText, limit: 8, error: error) { token in
                let bare = token.trimmingCharacters(in: CharacterSet(charactersIn: ":")).lowercased()
                guard token.count <= 80, SlackAutomationTrigger.normalizeEmoji(token) == bare else { return nil }
                return bare
            }
            match = .reaction(emoji: emoji.sorted(), bySelf: false)
        default: throw error
        }
        let value: SlackAutomationTrigger
        do { value = try .init(channel: channel, match: match) } catch { throw AutomationStateChangeError.invalidSlackTrigger }
        guard value.channel == channel, value.match == match else { throw error }
        try value.validateForAgentWrite()
        return .platform(.slack(value))
    }

    private func teamsTrigger() throws -> AutomationTrigger {
        let error = AutomationEditError.invalidTeamsScope
        let tenant = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tenant.count == 36, let tenantUUID = UUID(uuidString: tenant) else { throw error }
        let teams = try ids(secondary, error: error) { token in
            guard TeamsAutomationTrigger.isManualScopeID(token) else { return nil }
            if token.count == 36, let uuid = UUID(uuidString: token) { return uuid.uuidString.lowercased() }
            return token
        }
        let channels = try ids(tertiary, error: error) { TeamsAutomationTrigger.isManualScopeID($0) ? $0 : nil }
        // Validate before constructing: the legacy initializer trims empty text
        // to nil, which must not silently turn a filter into an unrestricted one.
        let text = quaternary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(text.count), quaternary.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AutomationEditError.invalidTeamsText
        }
        guard !teams.isEmpty else { throw error }
        let value = try TeamsAutomationTrigger(tenantID: tenantUUID.uuidString.lowercased(), teamIDs: teams,
            channelIDs: channels, messageContains: text)
        try value.validateForManualEditing()
        return .platform(.microsoftTeams(value))
    }

    var trigger: AutomationTrigger {
        get throws {
            switch kind {
            case .schedule:
                return .cron(expression: primary, timeZoneIdentifier: secondary.isEmpty ? TimeZone.current.identifier : secondary)
            case .connector:
                guard let connectorID = UUID(uuidString: primary.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw ConnectorEventFilterError.invalidConnector
                }
                let value = AutomationEventTrigger(connectorID: connectorID, kind: secondary, filtersJSON: Data(filtersJSON.utf8))
                try value.validateFilters()
                return .event(value)
            case .slack:
                return try slackTrigger()
            case .github:
                return try githubTrigger()
            case .teams:
                return try teamsTrigger()
            case .linear:
                guard kind.events.contains(where: { $0.rawValue == primary }) else {
                    throw AutomationStateChangeError.invalidLinearTrigger
                }
                let value = try LinearAutomationTrigger(event: primary, allowedEvents: Set(kind.events.map(\.rawValue)),
                    primaryIDs: linearIDs(secondary), secondaryIDs: linearIDs(tertiary),
                    statusIDs: linearIDs(statusIDs), cycleIDs: linearIDs(cycleIDs))
                try value.validateForAgentWrite()
                return .platform(.linear(value))
            case .sentry, .pagerDuty:
                let error: AutomationStateChangeError = kind == .sentry ? .invalidSentryTrigger : .invalidPagerDutyTrigger
                guard kind.events.contains(where: { $0.rawValue == primary }),
                      [tertiary, statusIDs, cycleIDs].allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    throw error
                }
                let values = try ids(secondary, error: error) { token in
                    let valid = kind == .sentry ? CaseAutomationTrigger.isSentryProjectID(token) : CaseAutomationTrigger.isPagerDutyServiceID(token)
                    return valid ? token : nil
                }
                let value = try CaseAutomationTrigger(event: primary, allowedEvents: Set(kind.events.map(\.rawValue)), primaryIDs: values)
                if kind == .sentry {
                    try value.validateForSentryAgentWrite()
                    return .platform(.sentry(value))
                }
                try value.validateForPagerDutyAgentWrite()
                return .platform(.pagerDuty(value))
            }
        }
    }
}

struct AutomationListenerEditor: View {
    @Environment(\.locale) private var uiLocale
    @Binding var listener: AutomationListenerDraft
    let canRemove: Bool
    let remove: () -> Void
    var allowedKinds: [AutomationListenerKind] = AutomationListenerKind.allCases
    var slackAgentID: UUID?
    static let connectorNotice = "Uses the exact connector UUID and event kind; no connection is created. All top-level JSON filters must match. Nested objects and arrays match exactly; value types are not converted. An empty object matches any valid object payload from this connector and kind."

    var body: some View {
        let _ = uiLocale.identifier
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker(FiliconLocalization.string("Trigger", language: uiLocale.identifier), selection: $listener.kind) {
                        ForEach(allowedKinds) { Text($0.label(language: uiLocale.identifier)).tag($0) }
                    }
                    if canRemove { Button(FiliconLocalization.string("Remove", language: uiLocale.identifier), role: .destructive, action: remove) }
                }
                fields
                if let message = listener.validationMessage, !isLookingUpSlackName {
                    Text(FiliconLocalization.string(message, language: uiLocale.identifier))
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(4)
        }
        .onChange(of: listener.kind) { _, kind in changeKind(kind) }
    }

    private var isLookingUpSlackName: Bool {
        slackAgentID != nil && listener.needsSlackConversationLookup
    }

    @ViewBuilder private var fields: some View {
        switch listener.kind {
        case .schedule:
            TextField(FiliconLocalization.string("Cron, alias, or @every 30m", language: uiLocale.identifier), text: $listener.primary)
            Picker(FiliconLocalization.string("Time zone", language: uiLocale.identifier), selection: $listener.secondary) {
                Text(FiliconLocalization.render("System (\(TimeZone.current.identifier))", language: uiLocale.identifier)).tag("")
                ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
            }
        case .connector:
            idField("Connector UUID", text: $listener.primary)
            idField("Event kind", text: $listener.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(FiliconLocalization.string("JSON filters", language: uiLocale.identifier)).font(.caption)
                TextField(FiliconLocalization.string("JSON filters", language: uiLocale.identifier), text: $listener.filtersJSON, axis: .vertical)
                    .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced)).lineLimit(3...8)
            }
            notice(Self.connectorNotice)
        case .slack:
            if let slackAgentID {
                idField("Slack conversation ID, #channel, or *", text: $listener.primary)
                if isLookingUpSlackName {
                    SlackRoutineChannelLookup(conversation: $listener.primary, agentID: slackAgentID).id(slackAgentID)
                }
            } else {
                idField("Slack conversation ID or *", text: $listener.primary)
            }
            Picker(FiliconLocalization.string("Match", language: uiLocale.identifier), selection: $listener.secondary) {
                ForEach(["message", "mention", "keyword", "reaction"], id: \.self) { match in
                    Text(FiliconLocalization.string(match.capitalized, language: uiLocale.identifier)).tag(match)
                }
            }
            if listener.secondary == "keyword" || !listener.tertiary.isEmpty { idField("Keyword", text: $listener.tertiary) }
            if listener.secondary == "reaction" || !listener.slackEmoji.isEmpty { idField("Emoji names, comma-separated", text: $listener.slackEmoji) }
            notice(slackAgentID == nil ? Self.slackNotice : Self.slackLookupNotice)
            notice(Self.ingressNotice)
        case .github:
            idField("owner/repository", text: $listener.primary)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(GitHubRoutineEvent.allCases) { event in
                    Toggle(isOn: $listener[gitHubEvent: event]) {
                        Text(FiliconLocalization.string(event.label, language: uiLocale.identifier))
                            .fixedSize(horizontal: false, vertical: true)
                    }.toggleStyle(.checkbox)
                }
            }
            idField("CI branch (required for CI events)", text: $listener.tertiary)
            idField("Allowed users, comma-separated (optional)", text: $listener.quaternary)
            notice(Self.githubNotice)
            notice(Self.ingressNotice)
        case .teams:
            Label(FiliconLocalization.string("Teams event requirements", language: uiLocale.identifier), systemImage: "exclamationmark.shield")
                .font(.callout.bold()).fixedSize(horizontal: false, vertical: true)
            teamsField("Tenant UUID", text: $listener.primary)
            teamsField("Graph UUIDs or exact Bot team IDs, comma-separated", text: $listener.secondary)
            teamsField("Channel IDs, comma-separated (optional)", text: $listener.tertiary)
            teamsField("Literal message filter (required, up to 120 characters)", text: $listener.quaternary)
            notice(Self.teamsFilterNotice)
            TeamsRoutineAvailabilityNotice()
        case .linear, .sentry, .pagerDuty:
            Picker(FiliconLocalization.string("Event", language: uiLocale.identifier), selection: $listener.primary) {
                ForEach(listener.kind.events) { event in
                    Text(FiliconLocalization.string(event.label, language: uiLocale.identifier)).tag(event.rawValue)
                }
            }
            if listener.kind == .linear {
                idField("Team UUIDs", text: $listener.secondary)
                if listener.primary != "endOfCycle" || !listener.tertiary.isEmpty {
                    idField("Project UUIDs", text: $listener.tertiary)
                }
                if listener.primary == "statusChanged" || !listener.statusIDs.isEmpty {
                    idField("New status UUIDs", text: $listener.statusIDs)
                }
                if listener.primary == "endOfCycle" || !listener.cycleIDs.isEmpty {
                    idField("Cycle UUIDs", text: $listener.cycleIDs)
                }
                notice(Self.linearNotice)
            } else {
                idField(listener.kind == .sentry ? "Project IDs (digits only)" : "Service IDs (case-sensitive)", text: $listener.secondary)
            }
            notice(Self.filterNotice)
            notice(Self.ingressNotice)
        }
    }

    static let filterNotice = "Optional filters: enter up to 50 IDs per field, separated by commas. Empty means any. Use IDs, not names or wildcards."
    static let ingressNotice = "Requires an existing verified event connection. Creating a routine does not connect an account or start a webhook. Future matching events may incur model costs."
    static let linearNotice = "Status filters apply only to status changes. Cycle completion uses team/cycle IDs, not projects, and requires an explicit completion event, not just an elapsed date. Clear incompatible filters when switching events."
    static let slackNotice = "Use a conversation ID (C/G/D...), not a channel or user name. * covers connected conversations only. Mention means the connected app or bot. Keyword: up to 120 characters. Reactions: up to 8 emoji names; empty means any. Self-only matching is unavailable. Clear incompatible filters when switching matches."
    static let slackLookupNotice = "Look up #channel through an active Slack connection. The routine saves its conversation ID. * covers connected conversations. Mention targets the connected bot. Keywords allow up to 120 characters. Reactions accept up to 8 emoji names or any emoji if left blank."
    static let githubNotice = "Select at least one event. CI requires one exact branch and ignores allowed users; each completed push workflow is separate, not an all-checks summary. Optional users: up to 50 logins, comma-separated. They filter PR owners, review actors and PR owners together, or the actor assigning an issue (not the assignee). Empty means any."
    static let teamsFilterNotice = "Each ID list accepts up to 50 entries before removing duplicates. Empty channel IDs means every channel in the selected teams. UUIDs ignore case; Bot and channel IDs are exact. Text matches a case-insensitive substring, including replies, not regex. A signed route and linked Microsoft account are required for restricted events."

    private func idField(_ key: String, text: Binding<String>) -> some View {
        let label = FiliconLocalization.string(key, language: uiLocale.identifier)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).fixedSize(horizontal: false, vertical: true)
            TextField("", text: text).accessibilityLabel(label)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func notice(_ key: String) -> some View {
        Text(FiliconLocalization.string(key, language: uiLocale.identifier))
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func teamsField(_ key: String, text: Binding<String>) -> some View {
        let label = FiliconLocalization.string(key, language: uiLocale.identifier)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).fixedSize(horizontal: false, vertical: true)
            TextField("", text: text, axis: .vertical).accessibilityLabel(label)
                .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading).lineLimit(1...4)
        }
    }

    private func changeKind(_ kind: AutomationListenerKind) {
        listener = AutomationListenerDraft.defaults(for: kind, id: listener.id)
    }
}

private struct SlackRoutineChannelLookup: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @Binding var conversation: String
    let agentID: UUID
    @State private var connectionID: UUID?
    @State private var request: Request?
    @State private var failure: String?

    private struct Request: Equatable {
        let id = UUID()
        let connectionID: UUID
        let name: String
    }

    var body: some View {
        let connections = model.slackConnectionsForRoutine(agentID: agentID)
        let pending = request
        VStack(alignment: .leading, spacing: 4) {
            if connections.isEmpty {
                Text(localized(SlackConversationLookupError.unavailable.localizedDescription))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Picker(localized("Slack connection"), selection: $connectionID) {
                        Text(localized("Choose…")).tag(nil as UUID?)
                        ForEach(connections) { connection in
                            let workspace = connection.profile?.workspaceID ?? connection.accountID
                            Text(workspace.map { "\(connection.displayName) (\($0))" } ?? connection.displayName)
                                .tag(Optional(connection.id))
                        }
                    }
                    Button(localized("Find Slack channel")) {
                        guard let connectionID else { return }
                        failure = nil
                        request = Request(connectionID: connectionID, name: conversation)
                    }
                    .disabled(request != nil || !connections.contains(where: { $0.id == connectionID }))
                    if request != nil { ProgressView().controlSize(.small) }
                }
            }
            if let failure {
                Text(localized(failure)).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: conversation) { _, _ in resetLookup() }
        .onChange(of: connectionID) { _, _ in resetLookup() }
        .onChange(of: connections.map(\.id)) { _, ids in
            if let connectionID, !ids.contains(connectionID) { self.connectionID = nil }
        }
        .task(id: pending?.id) {
            guard let lookup = pending, isCurrent(lookup) else { return }
            defer { if request == lookup { request = nil } }
            do {
                let id = try await model.resolveSlackConversationForRoutine(named: lookup.name,
                    connectionID: lookup.connectionID, agentID: agentID)
                if isCurrent(lookup) { conversation = id }
            } catch is CancellationError {
                return
            } catch {
                if isCurrent(lookup) {
                    failure = (error as? SlackConversationLookupError)?.localizedDescription
                        ?? "Slack lookup failed. Try again or enter the conversation ID."
                }
            }
        }
    }

    private func isCurrent(_ lookup: Request) -> Bool {
        !Task.isCancelled && request == lookup && conversation == lookup.name && connectionID == lookup.connectionID
    }

    private func resetLookup() {
        request = nil
        failure = nil
    }

    private func localized(_ key: String) -> String {
        FiliconLocalization.string(key, language: uiLocale.identifier)
    }
}

private struct ChannelWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var connectorID = "slack"
    @State private var displayName = ""
    @State private var channelIDs = ""
    @State private var token = ""
    @State private var clientID = ""
    @State private var slackChannelLookup = false
    @State private var authentication = ChannelAuthenticationChoice.botToken
    @State private var agentID: UUID?
    @State private var handoffToSkip: ChannelHandoffDiscardRequest?
    @State private var confirmingHandoffSkip = false
    var body: some View {
        let _ = uiLocale.identifier
        Form {
            Section(l10n("Connect a bot")) {
                Picker(l10n("Service"), selection: $connectorID) {
                    ForEach(model.channelDescriptors) { Text($0.displayName).tag($0.id) }
                }
                TextField(l10n("Display name"), text: $displayName)
                TextField(l10n("Channel IDs, comma-separated"), text: $channelIDs)
                Picker(l10n("Authentication"), selection: $authentication) {
                    Text(l10n("Bot token")).tag(ChannelAuthenticationChoice.botToken)
                    Text(l10n("OAuth in browser")).tag(ChannelAuthenticationChoice.oauth)
                }
                if authentication == .botToken {
                    SecureField(l10n("Bot token"), text: $token)
                } else {
                    TextField(l10n("OAuth client ID"), text: $clientID)
                    if connectorID == "slack" {
                        Toggle(l10n("Allow Slack channel lookup"), isOn: $slackChannelLookup)
                    }
                    Text(l10n("Filicon starts a single-use callback on 127.0.0.1, uses PKCE, and stores the resulting token only in macOS Keychain."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker(l10n("Respond as agent"), selection: $agentID) {
                    Text(l10n("Receive only")).tag(nil as UUID?)
                    ForEach(model.agents.filter { $0.archivedAt == nil }) { Text($0.name).tag(Optional($0.id)) }
                }
                Text(FiliconLocalization.string(BuiltInChannelManifests.all.first(where: { $0.id == connectorID })?.connectGuide ?? "Credentials are stored in macOS Keychain."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(model.channelOAuthInProgress ? l10n("Waiting for OAuth…") : l10n("Connect")) {
                    let values = (connectorID, displayName, channelIDs, token, clientID, agentID, authentication)
                    let allowLookup = slackChannelLookup
                    displayName = ""; channelIDs = ""; token = ""; clientID = ""
                    slackChannelLookup = false
                    Task {
                        if values.6 == .oauth {
                            await model.connectChannelOAuth(
                                connectorID: values.0, clientID: values.4, displayName: values.1,
                                channelIDs: values.2, agentID: values.5, slackChannelLookup: allowLookup
                            )
                        } else {
                            await model.createChannelConnection(
                                connectorID: values.0, displayName: values.1,
                                channelIDs: values.2, token: values.3, agentID: values.5
                            )
                        }
                    }
                }
                .disabled(
                    model.channelOAuthInProgress || channelIDs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (authentication == .botToken ? token.isEmpty : clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                )
            }
            if !model.channelFailureWakes.isEmpty {
                Section(l10n("Needs attention")) {
                    ForEach(model.channelFailureWakes) { wake in
                        HStack {
                            Label(wake.error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            Spacer()
                            Button(l10n("Acknowledge")) { Task { await model.acknowledgeChannelFailure(id: wake.id) } }
                        }
                    }
                }
            }
            Section(l10n("Connections")) {
                ForEach(model.channelConnections) { connection in ChannelConnectionRow(connection: connection) }
                if model.channelConnections.isEmpty { Text(l10n("No connected channels.")).foregroundStyle(.secondary) }
            }
            if !model.channelPendingAutomationGroups.isEmpty {
                Section(l10n("Pending automation events")) {
                    ForEach(model.channelPendingAutomationGroups) { group in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(group.connectionName.isEmpty ? l10n("Unavailable connection") : group.connectionName)
                                Text(group.availability == .waiting ? l10n("Waiting for delivery") : l10n("Source changed"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(group.count.formatted())
                            Text(l10n("pending events")).foregroundStyle(.secondary)
                            Button(l10n("Skip pending events"), role: .destructive) {
                                if let request = model.channelHandoffDiscardRequest(for: group) {
                                    handoffToSkip = request
                                    confirmingHandoffSkip = true
                                }
                            }
                        }
                    }
                }
            }
            Section(l10n("Recent inbound")) {
                ForEach(model.channelInboundEvents.suffix(100).reversed()) { event in
                    ChannelInboundRow(event: event)
                }
                if model.channelInboundEvents.isEmpty { Text(l10n("No inbound messages yet.")).foregroundStyle(.secondary) }
            }
            Section(l10n("Delivery queue")) {
                ForEach(model.channelDeliveries.suffix(100).reversed()) { delivery in
                    HStack {
                        Text(delivery.outbound.text).lineLimit(1)
                        Spacer()
                        Text(l10n("\(FiliconLocalization.string(delivery.status.rawValue)) · attempt \(delivery.attemptCount)")).font(.caption).foregroundStyle(delivery.status == .deadLetter ? .red : .secondary)
                    }
                }
            }
        }.formStyle(.grouped).navigationTitle(l10n("Channels"))
            .task { await model.refreshChannelHandoffGroups() }
            .confirmationDialog(l10n("Skip these pending events?"), isPresented: $confirmingHandoffSkip,
                titleVisibility: .visible, presenting: handoffToSkip) { request in
                Button(l10n("Skip events"), role: .destructive) {
                    Task { await model.discardChannelHandoffGroup(request) }
                }
            } message: { request in
                Text("\(request.group.connectionName.isEmpty ? l10n("Unavailable connection") : request.group.connectionName) · \(request.group.count.formatted()) \(l10n("pending events"))\n")
                + Text(l10n("Skipping removes these events from the delivery queue. Work already accepted may still run. This cannot be undone."))
            }
    }
}

private enum ChannelAuthenticationChoice: String, Hashable {
    case botToken
    case oauth
}

private struct ChannelConnectionRow: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let connection: ChannelConnection
    @State private var target = ""
    @State private var thread = ""
    @State private var text = ""
    @State private var attachments: [URL] = []

    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(l10n("Listening to: \(connection.accountLabel)")).font(.caption).foregroundStyle(.secondary)
                        if let profile = connection.profile {
                            Text(l10n("Authorized as \(profile.displayName) · \(profile.workspaceID ?? profile.id)"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(l10n("Refresh profile")) { Task { await model.refreshChannelProfile(id: connection.id) } }
                }
                HStack {
                    TextField(l10n("Target channel ID"), text: $target)
                    TextField(l10n("Thread ID (optional)"), text: $thread)
                    TextField(l10n("Message"), text: $text)
                    Button(l10n("Send")) {
                        let values = (target, thread, text, attachments)
                        text = ""; attachments = []
                        Task {
                            await model.sendChannelMessage(
                                connectionID: connection.id, channelID: values.0,
                                threadID: values.1, text: values.2, attachmentURLs: values.3
                            )
                        }
                    }.disabled(target.isEmpty || (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty))
                }
                HStack {
                    Button(l10n("Attach files…"), action: chooseAttachments)
                    if !attachments.isEmpty {
                        Text(attachments.map(\.lastPathComponent).joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Button(l10n("Clear")) { attachments = [] }
                    }
                }
                if let activity = connection.lastActivityAt { Text(l10n("Last activity \(activity.formatted())")).font(.caption).foregroundStyle(.secondary) }
            }.padding(.top, 6)
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(connection.displayName)
                    Text("\(connection.connectorID) · \(connection.agentID.flatMap { id in model.agents.first(where: { $0.id == id })?.name } ?? "receive only")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(l10n("Enabled"), isOn: Binding(
                    get: { connection.enabled },
                    set: { enabled in Task { await model.setChannelConnectionEnabled(id: connection.id, enabled: enabled) } }
                )).labelsHidden()
                Button(l10n("Remove"), role: .destructive) { Task { await model.removeChannelConnection(id: connection.id) } }
            }
        }
        .onAppear { target = connection.accountLabel.split(separator: ",").first.map(String.init) ?? "" }
    }

    private func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else { return }
        attachments = Array(panel.urls.prefix(10))
    }
}

private struct ChannelInboundRow: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let event: ChannelEnvelope
    @State private var emoji = "👍"

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(event.senderDisplayName).fontWeight(.semibold)
                Text("\(event.address.platform) · \(event.address.channelID)\(event.address.threadID.map { " · thread \($0)" } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(event.timestamp, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            Text(event.text).textSelection(.enabled)
            if !event.attachments.isEmpty {
                ForEach(event.attachments, id: \.blobID) { attachment in
                    Label("\(attachment.filename) · \(ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file))", systemImage: "paperclip")
                        .font(.caption).textSelection(.enabled)
                }
            }
            HStack {
                ForEach(event.reactions, id: \.emoji) { reaction in
                    Text("\(reaction.emoji) \(reaction.count)")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                TextField(l10n("Emoji"), text: $emoji).frame(width: 70)
                Button(l10n("React")) { Task { await model.setChannelReaction(event: event, emoji: emoji, removing: false) } }
                    .disabled(emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(l10n("Remove")) { Task { await model.setChannelReaction(event: event, emoji: emoji, removing: true) } }
                    .disabled(emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
    }
}

private struct MCPWorkspaceView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @State private var identifier = ""
    @State private var name = ""
    @State private var endpoint = "https://"
    @State private var stdioIdentifier = ""
    @State private var stdioName = ""
    @State private var executable = "/usr/bin/"
    @State private var arguments = ""
    var body: some View {
        let _ = uiLocale.identifier
        Form {
            Section(l10n("Add Streamable HTTP server")) {
                TextField(l10n("Identifier"), text: $identifier); TextField(l10n("Display name"), text: $name); TextField(l10n("HTTPS endpoint"), text: $endpoint)
                HStack {
                    Button(l10n("Add")) { let values = (identifier, name, endpoint); identifier = ""; name = ""; endpoint = "https://"; Task { await model.addMCPHTTPServer(identifier: values.0, displayName: values.1, endpoint: values.2) } }
                    Button(l10n("Reconnect All")) { Task { await model.refreshMCP() } }
                }
            }
            Section(l10n("Add local stdio server")) {
                TextField(l10n("Identifier"), text: $stdioIdentifier)
                TextField(l10n("Display name"), text: $stdioName)
                TextField(l10n("Absolute executable path"), text: $executable)
                TextField(l10n("Arguments (one per line)"), text: $arguments, axis: .vertical).lineLimit(2...5)
                Button(l10n("Add Local Server")) {
                    let values = (stdioIdentifier, stdioName, executable, arguments.split(whereSeparator: \.isNewline).map(String.init))
                    stdioIdentifier = ""; stdioName = ""; executable = "/usr/bin/"; arguments = ""
                    Task { await model.addMCPStdioServer(identifier: values.0, displayName: values.1, executable: values.2, arguments: values.3) }
                }
            }
            Section(l10n("Servers")) {
                ForEach(model.mcpConfigs.filter { config in
                    !model.mcpAccountDefinitions.contains { definition in
                        definition.managedReadOnly && definition.accounts.contains { $0.serverIdentifier == config.identifier }
                    }
                }) { config in
                    MCPServerEditor(config: config)
                }
            }
            MCPAccountsView()
            Section(l10n("Discovered tools (\(model.mcpCatalog.tools.count))")) {
                ForEach(model.mcpCatalog.tools) { tool in VStack(alignment: .leading) { Text(tool.name); Text(tool.serverIdentifier).font(.caption).foregroundStyle(.secondary) } }
            }
        }.formStyle(.grouped).navigationTitle(l10n("MCP Servers"))
    }
}

private struct MCPServerEditor: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let config: MCPServerConfig
    @State private var displayName = ""
    @State private var authorization = ""

    var body: some View {
        let _ = uiLocale.identifier
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(l10n("Display name"), text: $displayName)
                    Button(l10n("Rename")) { Task { await model.renameMCPServer(id: config.id, displayName: displayName) } }
                }
                if isHTTP {
                    HStack {
                        SecureField(l10n("Authorization header value"), text: $authorization)
                        Button(l10n("Save Token")) {
                            let token = authorization; authorization = ""
                            Task { await model.saveMCPAuthorization(id: config.id, token: token) }
                        }
                    }
                    Text(l10n("The token is stored in Keychain; configuration contains only its reference."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !toolNames.isEmpty {
                    Text(l10n("Tools")).font(.caption.bold())
                    ForEach(toolNames, id: \.self) { name in
                        Toggle(name, isOn: Binding(
                            get: { !config.disabledTools.contains(name) },
                            set: { enabled in Task { await model.setMCPToolEnabled(serverIdentifier: config.identifier, toolName: name, enabled: enabled) } }
                        ))
                    }
                }
                HStack {
                    Button(l10n("Reconnect")) { Task { await model.refreshMCP() } }
                    Spacer()
                    Button(l10n("Remove"), role: .destructive) { Task { await model.deleteMCPServer(id: config.id) } }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(config.displayName)
                    Text("\(config.identifier) · \(statusLabel)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(l10n("Enabled"), isOn: Binding(
                    get: { config.enabled },
                    set: { enabled in Task { await model.setMCPServerEnabled(id: config.id, enabled: enabled) } }
                )).labelsHidden()
            }
        }
        .onAppear { displayName = config.displayName }
        .onChange(of: config.displayName) { _, value in displayName = value }
    }

    private var isHTTP: Bool {
        switch config.transport { case .streamableHTTP, .legacySSE: true; case .stdio: false }
    }

    private var toolNames: [String] {
        let discovered = model.mcpCatalog.tools
            .filter { $0.serverIdentifier == config.identifier }
            .map(\.name)
        return Array(Set(discovered).union(config.disabledTools)).sorted()
    }

    private var statusLabel: String {
        switch model.mcpCatalog.statuses[config.identifier] {
        case .disabled: l10n("Disabled")
        case .connecting: l10n("Connecting")
        case .connected: l10n("Connected")
        case .needsAuth: l10n("Needs authentication")
        case .error(let message): message
        case nil: l10n("Not connected")
        }
    }
}

struct SettingsView: View {
    private enum SettingsSection: String, CaseIterable {
        case storage = "Storage and recovery"
        case appearance = "Appearance and locale"
        case conversationDefaults = "Conversation defaults"
        case providers = "AI providers"
        case chatGPTPlan = "ChatGPT plan"
        case cloudAgents = "Cloud agents"
        case notifications = "Notifications"
        case localTools = "Local tool permissions"
        case securityKey = "Security Key"
        case autoReview = "Auto-review"
        case workspaceFolders = "Authorized workspace folders"
        case updates = "Updates"
        case usage = "Usage"

        var isAvailable: Bool {
            if !FiliconReleaseProfile.limitedBeta { return true }
            return switch self {
            case .storage, .appearance, .conversationDefaults, .providers, .usage: true
            default: false
            }
        }
    }
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    @AppStorage(FiliconLocalization.preferenceKey) private var preferredLanguage = AppLanguage.system.rawValue
    @State private var provider: ProviderID = "openai"
    @State private var apiKey = ""
    @State private var status = ""
    @State private var keychainActionInProgress = false
    @State private var showRemoveProviderKeyConfirmation = false
    @State private var updateFeed = ""
    @State private var updateKey = ""
    @State private var cloudEndpoint = ""
    @State private var cloudCredentialReference = "default"
    @State private var cloudBearer = ""
    @State private var chatGPTAccountToRemove: ChatGPTPlanAccountStatus.Account?
    var body: some View {
        let _ = uiLocale.identifier
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                HStack {
                    Menu {
                        ForEach(SettingsSection.allCases.filter(\.isAvailable), id: \.self) { section in
                            Button(localized(section.rawValue)) { scroll.scrollTo(section, anchor: .top) }
                        }
                    } label: {
                        Label(localized("Jump to settings section"), systemImage: "list.bullet")
                    }
                    .fixedSize()
                    .accessibilityIdentifier("settings-section-menu")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
                Divider()
                settingsForm
            }
            .onChange(of: model.requestedSettingsDestination, initial: true) { _, _ in
                focusRequestedSettings(scroll)
            }
            .onChange(of: keychainActionInProgress) { _, _ in focusRequestedSettings(scroll) }
            .onChange(of: showRemoveProviderKeyConfirmation) { _, _ in focusRequestedSettings(scroll) }
        }
    }

    private var settingsForm: some View {
        Form {
            if FiliconReleaseProfile.limitedBeta {
                Text(localized("Limited beta: chat and attachments are available. Choose a provider and enter its API key; Demo is offline. Integrations are disabled."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            PersistenceRecoverySettingsSection()
                .id(SettingsSection.storage)
            Section(localized("Appearance and locale")) {
                Picker(localized("Language"), selection: $preferredLanguage) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(localized(language.localizationKey)).tag(language.rawValue)
                    }
                }
                Picker(localized("Theme"), selection: Binding(
                    get: { model.settings.theme },
                    set: { value in Task { await model.setTheme(value) } }
                )) {
                    Text(localized("System")).tag(ThemePreference.system)
                    Text(localized("Light")).tag(ThemePreference.light)
                    Text(localized("Dark")).tag(ThemePreference.dark)
                }
                Picker(localized("Time zone"), selection: Binding(
                    get: { model.settings.timeZoneIdentifier ?? "" },
                    set: { value in Task { await model.setTimeZone(value.isEmpty ? nil : value) } }
                )) {
                    Text("\(localized("System")) (\(TimeZone.current.identifier))").tag("")
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { identifier in
                        Text(identifier.replacingOccurrences(of: "_", with: " ")).tag(identifier)
                    }
                }
            }
            .id(SettingsSection.appearance)
            Section(localized("Conversation defaults")) {
                if let selected = model.selectedConversation {
                    Button(localized("Use current provider and model as default")) {
                        Task { await model.setDefaultModel(providerID: selected.providerID, modelID: selected.modelID) }
                    }
                }
                if let value = model.settings.defaultModel {
                    HStack {
                        Text(localized("Default"))
                        Spacer()
                        Text("\(value.providerID) / \(value.modelID)").foregroundStyle(.secondary)
                        Button(localized("Clear")) { Task { await model.clearDefaultModel() } }
                    }
                } else {
                    LabeledContent(localized("Default"), value: localized("App default"))
                }
                Picker(localized("If unavailable"), selection: Binding(
                    get: { model.settings.unavailableModelFallback },
                    set: { value in Task { await model.setUnavailableModelFallback(value) } }
                )) {
                    Text(localized("Same provider default")).tag(UnavailableModelFallbackPolicy.providerDefault)
                    Text(localized("First available provider")).tag(UnavailableModelFallbackPolicy.firstAvailable)
                    Text(localized("Do not replace")).tag(UnavailableModelFallbackPolicy.none)
                }
            }
            .id(SettingsSection.conversationDefaults)
            aiProviderSettings
            if !FiliconReleaseProfile.limitedBeta { chatGPTPlanSettings }
            if !FiliconReleaseProfile.limitedBeta {
            Section(localized("Cloud agents")) {
                TextField(localized("HTTPS endpoint"), text: $cloudEndpoint)
                TextField(localized("Keychain reference"), text: $cloudCredentialReference)
                SecureField(localized("Bearer token (leave blank to keep existing)"), text: $cloudBearer)
                Text(localized("The endpoint is persisted without credentials. Bearer tokens are stored only in macOS Keychain."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(localized("Save and Refresh")) {
                        Task {
                            await model.configureCloudAgents(
                                endpoint: cloudEndpoint,
                                credentialReference: cloudCredentialReference,
                                bearer: cloudBearer
                            )
                            cloudBearer = ""
                        }
                    }
                    .disabled(cloudEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if model.isRefreshingCloudAgents { ProgressView().controlSize(.small) }
                    Text(model.cloudAgentCatalog.isEmpty ? localized("Not loaded") : "\(model.cloudAgentCatalog.count) \(localized("available"))")
                        .foregroundStyle(.secondary)
                }
            }
            .id(SettingsSection.cloudAgents)
            Section(localized("Notifications")) {
                HStack {
                    Text(localized("Completion notifications"))
                    Spacer()
                    Text(notificationStatusLabel).foregroundStyle(.secondary)
                    Button(localized("Enable")) {
                        Task {
                            do { try await model.systemNotifications.requestAuthorization() }
                            catch { status = error.localizedDescription }
                        }
                    }
                }
            }
            .id(SettingsSection.notifications)
            Section(localized("Local tool permissions")) {
                Text(localized("Always still creates a signed, exact-operation receipt. Ask pauses the tool call until you allow it once. Never fails closed."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(localized("Set all local tools"), selection: Binding(
                    get: { model.settings.effectiveLocalToolPermission },
                    set: { value in Task { await model.setGlobalLocalToolPermission(value) } }
                )) {
                    Text(localized("Always")).tag(LocalToolPermission.always)
                    Text(localized("Ask")).tag(LocalToolPermission.ask)
                    Text(localized("Never")).tag(LocalToolPermission.never)
                }
                ForEach(LocalToolAction.allCases, id: \.self) { action in
                    Picker(localToolActionLabel(action), selection: Binding(
                        get: { model.localToolPermissions[action] ?? .ask },
                        set: { value in Task { await model.setLocalToolPermission(value, for: action) } }
                    )) {
                        Text(localized("Always")).tag(LocalToolPermission.always)
                        Text(localized("Ask")).tag(LocalToolPermission.ask)
                        Text(localized("Never")).tag(LocalToolPermission.never)
                    }
                }
            }
            .id(SettingsSection.localTools)
            Section(localized("Security Key")) {
                Toggle(localized("Use hardware security keys"), isOn: Binding(
                    get: { model.securityKeyEnabled && model.securityKeySupported },
                    set: { value in Task { await model.setSecurityKeyEnabled(value) } }
                ))
                .disabled(!model.securityKeySupported)
                Text(localized(model.securityKeySupported
                     ? l10n("Allow a remote Filicon computer to use a hardware security key connected to this Mac. Every request shows its origin and relying-party ID for one-time approval.")
                     : l10n("External hardware security keys require macOS 14.4 or later.")))
                    .font(.caption).foregroundStyle(.secondary)
                Text(securityKeyStatusLabel).font(.caption).foregroundStyle(.secondary)
                Text(localized("Bearer credentials remain in macOS Keychain. Authentication Services owns any PIN or biometric prompt; Filicon never collects a PIN and never falls back to a platform passkey."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .id(SettingsSection.securityKey)
            AutoReviewSettingsView()
                .id(SettingsSection.autoReview)
            Section(localized("Authorized workspace folders")) {
                Text(localized("Local file and process tools can use only these exact folders. Access is stored as macOS security-scoped bookmarks."))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.workspaceAuthorizations) { authorization in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(authorization.displayName)
                            Text(authorization.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        Button(localized("Remove"), role: .destructive) {
                            Task { await model.removeWorkspaceAuthorization(id: authorization.id) }
                        }
                    }
                }
                Button(localized("Authorize Folder…"), action: model.authorizeWorkspaceFolder)
            }
            .id(SettingsSection.workspaceFolders)
            Section(localized("Updates")) {
                let update = model.updateSettingsPresentation
                Picker(localized("Release track"), selection: Binding(
                    get: { model.settings.updatePolicy.effectiveTrack },
                    set: { value in Task { await model.setUpdateTrack(value) } }
                )) {
                    ForEach(model.settings.updatePolicy.enabledTracks.sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { track in
                        Text(localized(track.rawValue.capitalized)).tag(track)
                    }
                }
                Toggle(localized("Install downloaded updates when idle"), isOn: Binding(
                    get: { model.settings.updatePolicy.installWhenIdle },
                    set: { value in Task { await model.setInstallUpdatesWhenIdle(value) } }
                ))
                Text(localized("Updates are accepted only from HTTPS feeds and verified with the release signing key before installation."))
                    .font(.caption).foregroundStyle(.secondary)
                if let sourceHost = update.sourceHost {
                    LabeledContent(localized("Active update server"), value: sourceHost)
                }
                TextField(localized("HTTPS feed URL"), text: $updateFeed)
                SecureField(localized("Ed25519 public key (Base64)"), text: $updateKey)
                HStack {
                    Button(localized("Save Update Source")) { let values = (updateFeed, updateKey); Task { await model.configureUpdates(feedURL: values.0, publicKeyBase64: values.1) } }
                    if model.hasCustomUpdateSource {
                        Button(localized("Use Default Update Source")) {
                            updateFeed = ""; updateKey = ""
                            Task { await model.configureUpdates(feedURL: "", publicKeyBase64: "") }
                        }
                    }
                    Button(localized("Check Now")) { Task { await model.checkForUpdates() } }
                        .disabled(!update.canCheck)
                    if model.updateState.downloadableRelease != nil {
                        let downloadLabel = if case .connectionUnavailable(let phase) = model.updateState {
                            phase.retryLabel
                        } else {
                            localized("Download")
                        }
                        Button(downloadLabel) { Task { await model.downloadAvailableUpdate() } }
                    }
                    if model.updateState.stagedInstallation != nil {
                        let installLabel = if case .installBlocked = model.updateState {
                            localized("Retry Installation")
                        } else {
                            localized("Install and Relaunch")
                        }
                        Button(installLabel) { Task { await model.installStagedUpdate() } }
                    }
                }
                Label(updateStatusLabel, systemImage: updateStatusIcon)
                    .font(.caption).foregroundStyle(.secondary)
                if let percent = model.updateState.downloadProgressPercent {
                    ProgressView(value: Double(percent), total: 100)
                        .accessibilityLabel(Text(updateStatusLabel))
                }
            }
            .id(SettingsSection.updates)
            }
            Section(localized("Usage")) {
                let total = model.settings.usageByAccount.values.reduce(into: UsageCounters()) { partial, account in
                    let value = account.total
                    partial = UsageCounters(
                        requests: partial.requests + value.requests,
                        inputTokens: partial.inputTokens + value.inputTokens,
                        outputTokens: partial.outputTokens + value.outputTokens,
                        cacheReadTokens: partial.cacheReadTokens + value.cacheReadTokens,
                        cacheWriteTokens: partial.cacheWriteTokens + value.cacheWriteTokens,
                        costMicros: partial.costMicros + value.costMicros
                    )
                }
                LabeledContent(localized("Requests"), value: total.requests.formatted())
                LabeledContent(localized("Input tokens"), value: total.inputTokens.formatted())
                LabeledContent(localized("Output tokens"), value: total.outputTokens.formatted())
                if model.settings.usageByAccount.isEmpty {
                    Text(localized("No provider usage has been recorded on this Mac."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.settings.usageByAccount.keys.sorted(), id: \.self) { accountID in
                    if let account = model.settings.usageByAccount[accountID] {
                        DisclosureGroup(accountID) {
                            ForEach(account.providers.keys.sorted(), id: \.self) { providerID in
                                if let usage = account.providers[providerID] {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(providerID).font(.caption.bold()).textSelection(.enabled)
                                        Text(l10n("\(usage.requests.formatted()) requests · \(usage.inputTokens.formatted()) input · \(usage.outputTokens.formatted()) output"))
                                            .font(.caption).foregroundStyle(.secondary)
                                        if usage.cacheReadTokens > 0 || usage.cacheWriteTokens > 0 {
                                            Text(l10n("Cache: \(usage.cacheReadTokens.formatted()) read · \(usage.cacheWriteTokens.formatted()) write"))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        if usage.costMicros > 0 {
                                            Text(l10n("Recorded cost: \(Double(usage.costMicros) / 1_000_000, format: .currency(code: Locale.current.currency?.identifier ?? "USD"))"))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                Button(localized("Reset usage"), role: .destructive) { Task { await model.resetUsage() } }
            }
            .id(SettingsSection.usage)
        }
            .formStyle(.grouped)
            .background(WindowTitleAccessor(title: l10n("Filicon \(localized("Settings"))")).frame(width: 0, height: 0))
            .task {
                updateFeed = model.updateFeedURLString
                updateKey = model.updatePublicKeyBase64
                cloudEndpoint = model.cloudAgentEndpoint
                cloudCredentialReference = model.cloudAgentCredentialReference
                await model.systemNotifications.refreshAuthorization()
                await model.reloadLocalToolSettings()
            }
    }

    private var chatGPTPlanSettings: some View {
        Section(localized("ChatGPT plan")) {
            if let status = model.chatGPTPlanStatus {
                ForEach(status.accounts) { account in
                    chatGPTPlanAccountRow(account, active: account.id == status.activeClientID)
                }
            }
            if model.chatGPTPlanWaitingForBrowser {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(localized("Waiting for ChatGPT sign-in…"))
                    Spacer()
                    Button(localized("Cancel")) { model.cancelChatGPTPlanBrowserSignIn() }
                }
            } else {
                HStack {
                    Button(localized(model.chatGPTPlanStatus?.accounts.isEmpty != false ? "Continue with ChatGPT" : "Add ChatGPT account")) {
                        Task { await model.connectChatGPTPlan() }
                    }
                    .disabled(model.chatGPTPlanBusy)
                    if model.chatGPTPlanBusy { ProgressView().controlSize(.small) }
                    Spacer()
                    Link(localized("Manage ChatGPT usage"), destination: URL(string: "https://chatgpt.com/settings/usage")!)
                }
            }
            if let message = model.chatGPTPlanMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .id(SettingsSection.chatGPTPlan)
        .alert(localized("Remove saved ChatGPT connection?"), isPresented: Binding(
            get: { chatGPTAccountToRemove != nil }, set: { if !$0 { chatGPTAccountToRemove = nil } }
        ), presenting: chatGPTAccountToRemove) { account in
            Button(localized("Remove"), role: .destructive) {
                Task { await model.signOutChatGPTPlanAccount(account.id, forget: true) }
            }
            Button(localized("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(localized("Filicon will remove this saved registration. Reconnecting will require a new sign-in."))
        }
    }

    private func chatGPTPlanAccountRow(_ account: ChatGPTPlanAccountStatus.Account, active: Bool) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(account.registration.email ?? localized("ChatGPT account"))
                Text(String(account.id.suffix(6))).font(.caption).foregroundStyle(.secondary)
                if account.isSignedIn && !account.canUsePlan {
                    Text(localized("Allow ChatGPT plan usage to send messages.")).font(.caption).foregroundStyle(.secondary)
                } else if active {
                    Text(localized("Active")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !account.isSignedIn || !account.canUsePlan {
                Button(localized("Continue with ChatGPT")) { Task { await model.connectChatGPTPlan(clientID: account.id) } }
            } else if !active {
                Button(localized("Use this account")) { Task { await model.selectChatGPTPlanAccount(account.id) } }
            }
            if account.isSignedIn {
                Button(localized("Sign Out")) { Task { await model.signOutChatGPTPlanAccount(account.id) } }
            } else {
                Button(localized("Remove"), role: .destructive) { chatGPTAccountToRemove = account }
            }
        }
        .disabled(model.chatGPTPlanBusy)
    }

    private var aiProviderSettings: some View {
        let providers = model.descriptors.filter(\.requiresAPIKey)
        let selectedProvider = providers.first { $0.id == provider }
        let controlsDisabled = keychainActionInProgress || selectedProvider == nil
        return Section(localized("AI providers")) {
            Picker(localized("Provider"), selection: $provider) {
                ForEach(providers) { Text($0.displayName).tag($0.id) }
            }
            .disabled(keychainActionInProgress)
            .onChange(of: provider) { _, _ in apiKey = ""; status = "" }
            SecureField(localized("API key"), text: $apiKey)
                .disabled(controlsDisabled)
            Text(localized("Keys are stored only in the macOS Keychain. Filicon never reads another app's credentials."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(localized("Save to Keychain")) {
                    let selected = provider, key = apiKey
                    performKeychainAction {
                        try await model.saveAPIKey(key, providerID: selected)
                        apiKey = ""
                        return "Saved"
                    }
                }
                .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(localized("Allow Keychain Access")) {
                    let selected = provider
                    performKeychainAction {
                        try await model.authorizeProviderAPIKey(selected)
                        return "Keychain access confirmed."
                    }
                }
                Button(localized("Remove Saved API Key"), role: .destructive) {
                    showRemoveProviderKeyConfirmation = true
                }
            }
            .disabled(controlsDisabled)
            .confirmationDialog(localized("Remove Saved API Key?"), isPresented: $showRemoveProviderKeyConfirmation,
                                titleVisibility: .visible, presenting: selectedProvider) { selected in
                Button(localized("Remove Saved API Key"), role: .destructive) {
                    performKeychainAction {
                        try await model.removeProviderAPIKey(selected.id)
                        return "Saved API key removed."
                    }
                }
                Button(localized("Cancel"), role: .cancel) {}
            } message: { selected in
                Text(l10n("Enter the key again to use \(selected.displayName) in Filicon."))
            }
            HStack {
                Button(localized("Check Model List")) {
                    let selected = provider
                    performKeychainAction {
                        try await model.checkProviderModelList(selected).message
                    }
                }
                .disabled(controlsDisabled)
                if keychainActionInProgress { ProgressView().controlSize(.small) }
            }
            Text(localized(status.isEmpty ? "Checks the model list with the saved key without sending a chat message." : status))
                .font(.caption).foregroundStyle(.secondary)
            if model.selectedConversation != nil {
                HStack {
                    Button(localized("Refresh Current Model Catalog")) {
                        Task { await model.refreshModels(forceRefresh: true) }
                    }
                    .disabled(model.isLoadingModelSelection)
                    .accessibilityLabel(localized("Refresh current model catalog"))
                    if model.isLoadingModelSelection { ProgressView().controlSize(.small) }
                    Text(localized(model.modelCatalogStatusLabel)).foregroundStyle(.secondary)
                }
            }
        }
        .id(SettingsSection.providers)
    }

    private func focusRequestedSettings(_ scroll: ScrollViewProxy) {
        guard !keychainActionInProgress, !showRemoveProviderKeyConfirmation,
              let destination = model.requestedSettingsDestination else { return }
        let anchor: SettingsSection
        switch destination {
        case .cloudAgents:
            guard !FiliconReleaseProfile.limitedBeta else { return }
            anchor = .cloudAgents
        case .provider(let requested) where !FiliconReleaseProfile.limitedBeta && AppModel.isChatGPTPlanRoute(requested):
            anchor = .chatGPTPlan
        case .provider(let requested):
            guard model.descriptors.contains(where: { $0.id == requested && $0.requiresAPIKey }) else { return }
            provider = requested
            anchor = .providers
        }
        model.requestedSettingsDestination = nil
        DispatchQueue.main.async { scroll.scrollTo(anchor, anchor: .top) }
    }

    private func performKeychainAction(_ action: @escaping @MainActor () async throws -> String) {
        guard !keychainActionInProgress else { return }
        keychainActionInProgress = true
        status = ""
        Task { @MainActor in
            defer { keychainActionInProgress = false }
            do { status = try await action() }
            catch is CancellationError { status = "Cancelled" }
            catch { status = error.localizedDescription }
        }
    }

    private func localized(_ key: String) -> String {
        FiliconLocalization.string(key)
    }

    private var notificationStatusLabel: String {
        switch model.systemNotifications.authorizationStatus {
        case .authorized: localized("Enabled")
        case .denied: localized("Denied in System Settings")
        case .provisional: localized("Provisional")
        case .ephemeral: localized("Temporary")
        case .notDetermined: localized("Not enabled")
        @unknown default: localized("Unknown")
        }
    }

    private var securityKeyStatusLabel: String {
        switch model.securityKeyStatus {
        case .disabled: localized("Disabled")
        case .disconnected: localized("Disconnected")
        case .reconnecting(let attempt): "\(localized("Reconnecting")) (\(localized("attempt")) \(attempt))"
        case .connected: localized("Connected")
        case .awaitingConsent(let origin, let rpID): "\(localized("Awaiting approval for")) \(origin) (\(rpID))"
        case .waitingForSystemPIN: localized("Follow the macOS PIN or verification prompt")
        case .waitingForPresence: localized("Touch your hardware security key")
        case .completed: localized("Last request completed")
        case .failed(let message): message
        }
    }

    private var updateStatusLabel: String {
        switch model.updateState {
        case .idle: localized("Update checks are idle")
        case .checking: localized("Checking for updates…")
        case .upToDate(let date): "\(localized("Up to date")) · \(localized("checked")) \(date.formatted(date: .omitted, time: .shortened))"
        case .requiredUpdateUnavailable: localized("A compatible version that meets the requirement is unavailable.")
        case .incompatibleSystem(_, let minimumVersion): UpdateState.incompatibleSystemLabel(minimumVersion: minimumVersion)
        case .available(let release): "\(localized("Version")) \(release.version) (\(release.build)) \(localized("is available"))"
        case .downloading(_, 100): model.updateState.downloadStatusLabel
        case .downloading(let release, _): "\(localized("Downloading")) \(release.version)…"
        case .staged(let update, _): "\(localized("Version")) \(update.release.version) \(localized("is verified and ready"))"
        case .installBlocked(_, _, let reason): reason.message
        case .installing(let update): "\(localized("Installing version")) \(update.release.version)…"
        case .connectionUnavailable(let phase): phase.message
        case .failed(let message): "\(localized("Update failed")): \(message)"
        }
    }

    private var updateStatusIcon: String {
        switch model.updateState {
        case .available, .staged: "arrow.down.circle.fill"
        case .connectionUnavailable: "wifi.slash"
        case .failed, .requiredUpdateUnavailable, .incompatibleSystem, .installBlocked: "exclamationmark.triangle.fill"
        case .checking, .downloading, .installing: "arrow.triangle.2.circlepath"
        case .idle, .upToDate: "checkmark.shield"
        }
    }

    private func localToolActionLabel(_ action: LocalToolAction) -> String {
        switch action {
        case .runCommand: localized("Run and manage processes")
        case .sendInput: localized("Send process input")
        case .readFile: localized("Read files")
        case .listDirectory: localized("List directories")
        case .writeFile: localized("Write files")
        }
    }
}

private extension ThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct LocalToolApprovalView: View {
    @Environment(\.locale) private var uiLocale
    @EnvironmentObject private var model: AppModel
    let request: ToolApprovalRequest

    var body: some View {
        let _ = uiLocale.identifier
        VStack(alignment: .leading, spacing: 18) {
            Label(l10n("Allow this local action?"), systemImage: "exclamationmark.shield")
                .font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text(l10n("Action")).foregroundStyle(.secondary)
                    Text(actionLabel).fontWeight(.semibold)
                }
                GridRow {
                    Text(l10n("Target")).foregroundStyle(.secondary)
                    Text(request.title).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
                GridRow {
                    Text(l10n("Reason")).foregroundStyle(.secondary)
                    Text(request.reason).textSelection(.enabled)
                }
            }
            Text(l10n("Allow Once is bound to this exact tool call. Persistent choices apply to this action for every agent and can be changed in Settings."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(l10n("Deny")) { model.resolveLocalToolApproval(id: request.id, allowed: false) }
                    .keyboardShortcut(.cancelAction)
                Button(l10n("Never")) { model.persistLocalToolApproval(request, permission: .never) }
                Spacer()
                Button(l10n("Always Allow")) { model.persistLocalToolApproval(request, permission: .always) }
                    .disabled(!model.canPersistAlwaysLocalToolApproval())
                    .help(model.canPersistAlwaysLocalToolApproval()
                          ? l10n("Always allow this local action")
                          : l10n("Managed policy does not allow a persistent Always choice"))
                Button(l10n("Allow Once")) { model.resolveLocalToolApproval(id: request.id, allowed: true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(minWidth: 540)
    }

    private var actionLabel: String {
        switch request.action {
        case .runCommand: l10n("Run or manage process")
        case .sendInput: l10n("Send process input")
        case .readFile: l10n("Read file")
        case .listDirectory: l10n("List directory")
        case .writeFile: l10n("Write file")
        }
    }
}
