import Foundation
import FiliconUpdater
import AppKit

@MainActor
private func showUpdateProblem(_ error: Error, targetApplication: URL?) {
    let installationCompleted: Bool
    if case .relaunchFailed? = error as? UpdateError { installationCompleted = true }
    else { installationCompleted = false }
    let presentation = UpdateFailurePresentation(errorDescription: error.localizedDescription,
        preferredLanguages: Locale.preferredLanguages, installationCompleted: installationCompleted)
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.alertStyle = installationCompleted ? .warning : .critical
    alert.messageText = presentation.title
    alert.informativeText = presentation.explanation
    alert.addButton(withTitle: presentation.closeButton)
    alert.addButton(withTitle: presentation.copyButton)
    let installedApplication = installationCompleted ? targetApplication : nil
    if installedApplication != nil { alert.addButton(withTitle: presentation.revealButton) }

    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 120))
    scroll.hasVerticalScroller = true
    scroll.borderType = .bezelBorder
    let details = NSTextView(frame: scroll.bounds)
    details.isEditable = false
    details.isSelectable = true
    details.isVerticallyResizable = true
    details.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    details.string = presentation.details
    details.setAccessibilityLabel(presentation.detailsLabel)
    details.textContainer?.widthTracksTextView = true
    details.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
    scroll.documentView = details
    alert.accessoryView = scroll
    application.activate(ignoringOtherApps: true)
    let response = alert.runModal()
    if response == .alertSecondButtonReturn {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(presentation.details, forType: .string)
    } else if response == .alertThirdButtonReturn, let installedApplication {
        NSWorkspace.shared.activateFileViewerSelecting([installedApplication])
    }
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: FiliconUpdateHelper <install-plan.json>\n".utf8))
    exit(2)
}

var targetApplication: URL?
do {
    let planURL = URL(fileURLWithPath: CommandLine.arguments[1])
    let data = try Data(contentsOf: planURL)
    let plan = try JSONDecoder().decode(PreparedUpdateInstall.self, from: data)
    targetApplication = plan.targetApplication
    try PreparedUpdateApplier.apply(plan)
} catch {
    FileHandle.standardError.write(Data("Filicon updater: \(error.localizedDescription)\n".utf8))
    showUpdateProblem(error, targetApplication: targetApplication)
    exit(1)
}
