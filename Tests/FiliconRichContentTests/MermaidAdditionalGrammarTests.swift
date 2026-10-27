import AppKit
import Foundation
import Testing
@testable import FiliconRichContent

@MainActor @Suite("Additional offline diagram grammars", .serialized, .timeLimit(.minutes(1)))
struct MermaidAdditionalGrammarTests {
    private static let sources: [String: String] = [
        "gitGraph": "gitGraph\ncommit id: \"Design\"\nbranch prototype\ncommit id: \"Review\"\ncheckout main\nmerge prototype id: \"Delivery\"",
        "xychart": "xychart-beta\ntitle \"Delivery\"\nx-axis [Plan, Build, Review]\ny-axis \"Tasks\" 0 --> 10\nbar [3, 7, 5]\nline [2, 6, 8]",
        "sankey": "sankey-beta\nDelivery,Build,5\nDelivery,Review,3\nBuild,Release,5\nReview,Release,3",
        "block": "block-beta\ncolumns 3\ndesign[\"Delivery design\"] build[\"Build\"] review[\"Review\"]\ndesign --> build\nbuild --> review",
        "packet": "packet-beta\n0-7: \"Delivery\"\n8-15: \"Kind\"\n16-31: \"Length\"",
        "kanban": "kanban\n  planned[Planned]\n    design[Delivery design]\n  active[In progress]\n    build[Delivery build]\n  complete[Complete]\n    review[Delivery review]",
        "C4Context": "C4Context\ntitle Delivery\nPerson(reviewer, \"Reviewer\", \"Checks delivery\")\nSystem(service, \"Delivery service\", \"Queues jobs\")\nRel(reviewer, service, \"Reviews\")",
    ]

    @Test(arguments: ["gitGraph", "xychart", "sankey", "block", "packet", "kanban", "C4Context"], [MermaidTheme.light, .dark])
    func bundledEngineProducesValidatedOutputForAdditionalGrammars(kind: String, theme: MermaidTheme) async throws {
        _ = NSApplication.shared
        let driver = GrammarDriver(), renderer = OfflineMermaidRenderer(driver: driver)
        defer { renderer.shutdown() }
        let source = try #require(Self.sources[kind])
        let result = try await renderer.render(source: source, theme: theme)
        if let output = ProcessInfo.processInfo.environment["FILICON_MERMAID_GRAMMAR_OUTPUT"], let raw = driver.rawSVG {
            let directory = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: directory.appending(path: "\(kind)-\(theme.rawValue).svg"))
            if kind == "gitGraph", theme == .light {
                let web = try #require(driver.base.webView)
                let catalog = try await web.callAsyncJavaScript("return mermaid.getRegisteredDiagramsMetadata()",
                    arguments: [:], in: nil, contentWorld: .defaultClient)
                let rows = try #require(catalog as? [[String: String]])
                try JSONSerialization.data(withJSONObject: rows.sorted { $0["id", default: ""] < $1["id", default: ""] }, options: [.prettyPrinted, .sortedKeys])
                    .write(to: directory.appending(path: "catalog.json"))
            }
        }
        guard case .rendered(let svg) = result else {
            Issue.record("Expected validated \(kind) in \(theme.rawValue): \(result)")
            return
        }
        #expect(svg.width.isFinite && svg.width > 0 && svg.height.isFinite && svg.height > 0)
        #expect(svg.markup.contains("Delivery"))
        #expect(MermaidSVG.validated(svg.markup) == svg)
        #expect(driver.base.webView?.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(driver.base.webView?.window == nil)
    }

    @MainActor private final class GrammarDriver: MermaidRenderDriver {
        let base = MermaidWebRenderDriver()
        var rawSVG: String?
        func start(source: String, theme: MermaidTheme, completion: @escaping @MainActor (Result<String, MermaidEngineFailure>) -> Void) {
            base.start(source: source, theme: theme) { [weak self] result in
                if case .success(let value) = result { self?.rawSVG = value }
                completion(result)
            }
        }
        func cancel() { base.cancel() }
    }
}
