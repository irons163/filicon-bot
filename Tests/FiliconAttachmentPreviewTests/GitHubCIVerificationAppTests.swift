import AppKit
import SwiftUI
import CustomDump
import Foundation
import Testing
import FiliconAutomations
import FiliconAppServices
import FiliconDomain
@testable import Filicon

@MainActor @Suite("GitHub CI verification settings", .serialized, .timeLimit(.minutes(1)))
struct GitHubCIVerificationAppTests {
    @Test func nativeSettingsSaveSeparateKeychainReferencesAndRemoveBothWithoutExecution() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ci-settings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let saved = await model.saveAutomationIngressRoute(name: "Verified CI", provider: .github, secret: "ci-signing-app-fixture",
            githubRepository: "Example/Project", githubBranch: "feature/ci", githubToken: "ci-read-app-fixture",
            githubRequiredContexts: ["build / tests", "status, one"], githubRequiredAppChecks: "123:build / tests\n456:lint")
        try #require(saved)
        let route = try #require(model.automationIngressRoutes.first)
        let configuration = try #require(route.githubCI)
        expectNoDifference(configuration.requiredCheckNames, ["build / tests", "status, one"])
        expectNoDifference(configuration.appChecks, [.init(name: "build / tests", appID: 123), .init(name: "lint", appID: 456)])
        let signing = CredentialRef(providerID: .init(rawValue: "automation.ingress.\(route.secretReference)"))
        let read = CredentialRef(providerID: .init(rawValue: "automation.ingress.\(configuration.tokenReference)"))
        defer { Task { try? await model.credentials.remove(signing); try? await model.credentials.remove(read) } }
        #expect(signing != read)
        let signingValue = try await model.credentials.value(for: signing), readValue = try await model.credentials.value(for: read)
        expectNoDifference(signingValue, "ci-signing-app-fixture"); expectNoDifference(readValue, "ci-read-app-fixture")
        let controller = try AutomationIngressController(stateURL: root.appending(path: "automation-ingress.json"),
            auditURL: root.appending(path: "automation-ingress-audit.json"),
            secrets: ClosureAutomationIngressSecretProvider { _ in Issue.record("Reopening read a secret"); return Data() }) { _ in
                Issue.record("Saving or reopening executed a webhook"); return false
            }
        let reopened = await controller.routes(); expectNoDifference(reopened, [route])
        let bytes = try Data(contentsOf: root.appending(path: "automation-ingress.json"))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("app-fixture"))
        #expect(model.automationHistory.isEmpty && model.workflowRuns.isEmpty)
        await model.removeAutomationIngressRoute(id: route.id)
        #expect(model.automationIngressRoutes.isEmpty)
        let signingExists = await model.credentials.contains(signing), readExists = await model.credentials.contains(read)
        #expect(!signingExists && !readExists)
    }

    @Test(arguments: ["repository", "branch", "token", "provider", "checks", "app-checks"])
    func invalidConfigurationDoesNotSaveAnyRoute(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ci-invalid-settings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let saved = await model.saveAutomationIngressRoute(name: "CI", provider: mode == "provider" ? .generic : .github,
            secret: "ci-invalid-signing-fixture", githubRepository: mode == "repository" ? "owner/repo?x" : "owner/repo",
            githubBranch: mode == "branch" ? "main..bad" : "main", githubToken: mode == "token" ? "" : "ci-invalid-read-fixture",
            githubRequiredContexts: mode == "checks" ? ["duplicate", "duplicate"] : [],
            githubRequiredAppChecks: mode == "app-checks" ? "not-an-id:build" : "")
        #expect(!saved && model.automationIngressRoutes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "automation-ingress.json").path))
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func completeVerificationFormRendersWithoutClippedInstructions(language: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            for width in [360.0, 560.0] {
                try await withUIRenderTurn(language: language) {
                    let content = GitHubCIVerificationFields(enabled: .constant(true), repository: .constant("example/project"),
                        branch: .constant("feature/ci"), token: .constant(""), requiredContexts: .constant("build\ntest"),
                        requiredAppChecks: .constant("123:build"))
                        .padding(20).frame(width: width).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light)
                    let host = NSHostingView(rootView: content)
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: width, height: 600); host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 600)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path:
                            "github-ci-\(language)-\(dark ? "dark" : "light")-\(Int(width)).png"))
                    }
                }
            }
        }
    }
}
