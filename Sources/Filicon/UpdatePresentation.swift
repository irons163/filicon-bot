import Foundation
import FiliconUpdater

enum UpdatePresentationAction: Equatable {
    case check
    case download
    case install
}

extension UpdateState {
    var downloadStatusLabel: String {
        downloadProgressPercent == 100 ? l10n("Verifying update…") : l10n("Downloading update…")
    }

    static func incompatibleSystemLabel(minimumVersion: String) -> String {
        l10n("Updating Filicon requires macOS \(minimumVersion) or later.")
    }
}

extension UpdateConnectionPhase {
    var message: String {
        switch self {
        case .checking: l10n("Cannot reach the update server")
        case .downloading: l10n("Update download interrupted")
        }
    }

    var retryAction: UpdatePresentationAction {
        switch self {
        case .checking: .check
        case .downloading: .download
        }
    }

    var retryLabel: String {
        switch self {
        case .checking: l10n("Retry")
        case .downloading: l10n("Retry download")
        }
    }
}

extension UpdateInstallBlock {
    var message: String {
        switch self {
        case .readOnlyVolume: l10n("Filicon is on a read-only disk. Copy it to Applications and open that copy.")
        case .permissionDenied: l10n("Filicon cannot update in this folder. Move it to a folder you can write to and reopen it.")
        case .insufficientSpace: l10n("Free up space on the disk where Filicon is installed, then retry the installation.")
        case .locationUnavailable: l10n("Filicon's installation location is unavailable. Reopen the installed app and try again.")
        }
    }
}

struct UpdateSettingsPresentation {
    let sourceHost: String?
    let canCheck: Bool

    init(configuration: UpdateConfiguration?, state: UpdateState) {
        sourceHost = configuration?.feedURL.host
        switch state {
        case .checking, .downloading, .installing:
            canCheck = false
        default:
            canCheck = configuration != nil
        }
    }
}

struct UpdatePillPresentation: Equatable {
    let label: String
    let symbolName: String
    let action: UpdatePresentationAction?
    let isError: Bool

    static func make(state: UpdateState) -> Self? {
        switch state {
        case .idle, .upToDate, .requiredUpdateUnavailable, .incompatibleSystem: nil
        case .checking: .init(label: l10n("Checking for updates…"), symbolName: "arrow.triangle.2.circlepath", action: nil, isError: false)
        case .available(let release): .init(label: l10n("Update \(release.version)"), symbolName: "arrow.down.circle", action: .download, isError: false)
        case .downloading: .init(label: state.downloadStatusLabel, symbolName: "arrow.down.circle", action: nil, isError: false)
        case .staged: .init(label: l10n("Install Update"), symbolName: "arrow.clockwise.circle.fill", action: .install, isError: false)
        case .installBlocked: .init(label: l10n("Retry Installation"), symbolName: "exclamationmark.triangle.fill", action: .install, isError: true)
        case .installing: .init(label: l10n("Installing update…"), symbolName: "arrow.triangle.2.circlepath", action: nil, isError: false)
        case .connectionUnavailable(let phase):
            .init(label: "\(phase.message) · \(phase.retryLabel)", symbolName: "wifi.slash", action: phase.retryAction, isError: true)
        case .failed: .init(label: l10n("Update failed — Retry"), symbolName: "exclamationmark.triangle.fill", action: .check, isError: true)
        }
    }
}

struct RequiredUpdatePresentation: Equatable {
    let status: String
    let actionLabel: String?
    let action: UpdatePresentationAction?
    let isError: Bool

    static func make(state: UpdateState) -> Self {
        switch state {
        case .idle, .upToDate:
            .init(status: "A required update must be installed to continue.", actionLabel: "Check for Update", action: .check, isError: false)
        case .requiredUpdateUnavailable:
            .init(status: l10n("A compatible version that meets the requirement is unavailable."),
                  actionLabel: l10n("Check Now"), action: .check, isError: true)
        case .incompatibleSystem(_, let minimumVersion):
            .init(status: UpdateState.incompatibleSystemLabel(minimumVersion: minimumVersion),
                  actionLabel: l10n("Check Now"), action: .check, isError: true)
        case .checking:
            .init(status: "Preparing the required update…", actionLabel: nil, action: nil, isError: false)
        case .available:
            .init(status: "The required update is ready to download.", actionLabel: "Download Update", action: .download, isError: false)
        case .downloading:
            .init(status: state.downloadStatusLabel, actionLabel: nil, action: nil, isError: false)
        case .staged:
            .init(status: "The required update is verified and ready.", actionLabel: "Install and Relaunch", action: .install, isError: false)
        case .installBlocked(_, _, let reason):
            .init(status: reason.message, actionLabel: l10n("Retry Installation"), action: .install, isError: true)
        case .installing:
            .init(status: "Installing the required update…", actionLabel: nil, action: nil, isError: false)
        case .connectionUnavailable(let phase):
            .init(status: phase.message, actionLabel: phase.retryLabel, action: phase.retryAction, isError: true)
        case .failed:
            .init(status: "The required update could not be prepared.", actionLabel: "Retry", action: .check, isError: true)
        }
    }
}
