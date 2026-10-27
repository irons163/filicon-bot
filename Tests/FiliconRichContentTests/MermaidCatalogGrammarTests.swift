import AppKit
import Foundation
import Testing
@testable import FiliconRichContent

@MainActor @Suite("Remaining bundled diagram grammars", .serialized, .timeLimit(.minutes(1)))
struct MermaidCatalogGrammarTests {
    private static let sources: [String: String] = [
        "architecture": "architecture-beta\ngroup delivery(cloud)[Delivery]\nservice api(server)[API] in delivery\nservice store(database)[Storage] in delivery\napi:R -- L:store",
        "radar": "radar-beta\ntitle Delivery\naxis quality[\"Quality\"], pace[\"Pace\"], clarity[\"Clarity\"]\ncurve plan[\"Plan\"]{4, 3, 5}\ncurve actual[\"Actual\"]{3, 4, 4}\nmax 5\nmin 0",
        "treemap": "treemap-beta\n\"Delivery\"\n  \"Design\": 6\n  \"Build\": 10\n  \"Review\": 4",
        "venn": "venn-beta\ntitle Delivery\nset Design\nset Build\nset Review\nunion Design,Build[\"Prototype\"]\nunion Design,Build,Review[\"Ready\"]",
        "cynefin": "cynefin-beta\ntitle Delivery\ncomplex\n  \"Investigate\"\ncomplicated\n  \"Review\"\nclear\n  \"Release\"\nchaotic\n  \"Recover\"\nconfusion\n  \"Route\"",
        "swimlane": "swimlane-beta LR\nsubgraph planning[Delivery planning]\n  draft[Design]\nend\nsubgraph team[Team]\n  build[Build]\n  review[Review]\nend\ndraft --> build --> review",
        "treeView": "treeView-beta\n├── Delivery/\n│   ├── design.txt\n│   └── review.txt\n└── release.txt",
        "ishikawa": "ishikawa-beta\n    Delivery\n    Process\n        Review delay\n    People\n        Missing context\n    Equipment\n        Build queue",
        "wardley": "wardley-beta\ntitle Delivery\nanchor User [0.95, 0.5]\ncomponent Delivery [0.6, 0.4]\ncomponent Storage [0.3, 0.8]\nUser -> Delivery\nDelivery -> Storage\nevolve Delivery 0.7",
        "eventmodeling": "eventmodeling\ntf 01 ui Delivery\ntf 02 cmd Review\ntf 03 evt Released",
        "railroad": "railroad-beta\ntitle Delivery\ndelivery = sequence(nonterminal(\"task\"), choice(terminal(\"Release\"), terminal(\"Wait\")));\ntask = terminal(\"Review\");",
        "railroadEbnf": "railroad-ebnf-beta\ntitle \"Delivery\"\ndelivery = task, [\"Release\"];\ntask = \"Review\";",
        "railroadAbnf": "railroad-abnf-beta\ntitle \"Delivery\"\ndelivery = task [ \"Release\" ] ;\ntask = \"Review\" ;",
        "railroadPeg": "railroad-peg-beta\ntitle \"Delivery\"\ndelivery <- task (\"Release\" / \"Wait\")? ;\ntask <- \"Review\" ;",
        "flowchart-elk": "flowchart-elk LR\nA[Delivery] --> B[Ready]",
        "info": "info",
    ]

    @Test(arguments: ["architecture", "radar", "treemap", "venn", "cynefin", "swimlane", "treeView", "ishikawa", "wardley", "eventmodeling", "railroad", "railroadEbnf", "railroadAbnf", "railroadPeg", "flowchart-elk", "info"], [MermaidTheme.light, .dark])
    func remainingRegisteredGrammarsHaveExplicitOfflineResults(kind: String, theme: MermaidTheme) async throws {
        _ = NSApplication.shared
        let driver = CatalogDriver(), renderer = OfflineMermaidRenderer(driver: driver)
        defer { renderer.shutdown() }
        let source = try #require(Self.sources[kind])
        let result = try await renderer.render(source: source, theme: theme)
        let outcome: String
        switch result { case .rendered: outcome = "rendered"; case .fallback(let error): outcome = error.rawValue }
        if let output = ProcessInfo.processInfo.environment["FILICON_MERMAID_CATALOG_OUTPUT"] {
            let directory = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let raw = driver.rawSVG { try Data(raw.utf8).write(to: directory.appending(path: "\(kind)-\(theme.rawValue).svg")) }
            try JSONSerialization.data(withJSONObject: ["kind": kind, "theme": theme.rawValue, "outcome": outcome], options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appending(path: "\(kind)-\(theme.rawValue).json"))
        }
        if kind == "info" {
            #expect(result == .fallback(.unsafeOutput)) // Diagnostic output has no viewBox.
            return
        }
        guard case .rendered(let svg) = result else {
            Issue.record("Offline \(kind) / \(theme.rawValue): \(outcome)")
            return
        }
        #expect(svg.width.isFinite && svg.width > 0 && svg.height.isFinite && svg.height > 0)
        #expect(svg.markup.contains(kind.hasPrefix("railroad") ? "Review" : "Delivery"))
        #expect(MermaidSVG.validated(svg.markup) == svg)
        #expect(driver.base.webView?.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(driver.base.webView?.window == nil)
    }

    private static let reviewedFamilies: [String: [String]] = [
        "architecture": ["architecture"],
        "block": ["block"],
        "c4": ["c4"],
        "class": ["class", "classDiagram"],
        "cynefin": ["cynefin"],
        "er": ["er"],
        "eventmodeling": ["eventmodeling"],
        "flowchart": ["flowchart", "flowchart-elk", "flowchart-v2"],
        "gantt": ["gantt"],
        "gitGraph": ["gitGraph"],
        "ishikawa": ["ishikawa"],
        "journey": ["journey"],
        "kanban": ["kanban"],
        "mindmap": ["mindmap"],
        "packet": ["packet"],
        "pie": ["pie"],
        "quadrantChart": ["quadrantChart"],
        "radar": ["radar"],
        "railroad": ["railroad", "railroadAbnf", "railroadEbnf", "railroadPeg"],
        "requirement": ["requirement"],
        "sankey": ["sankey"],
        "sequence": ["sequence"],
        "state": ["state", "stateDiagram"],
        "swimlane": ["swimlane"],
        "timeline": ["timeline"],
        "treeView": ["treeView"],
        "treemap": ["treemap"],
        "venn": ["venn"],
        "wardley": ["wardley"],
        "xychart": ["xychart"],
    ]

    @Test func registeredCatalogHasAReviewedFamilyOrControlOutcomeForEveryID() async throws {
        _ = NSApplication.shared
        let driver = CatalogDriver(), renderer = OfflineMermaidRenderer(driver: driver)
        defer { renderer.shutdown() }
        let result = try await renderer.render(source: "flowchart LR\nA[Delivery] --> B[Ready]", theme: .light)
        guard case .rendered = result else { Issue.record("Catalog bootstrap must render"); return }
        let web = try #require(driver.base.webView)
        let value = try await web.callAsyncJavaScript("return mermaid.getRegisteredDiagramsMetadata()", arguments: [:], in: nil, contentWorld: .defaultClient)
        let rows = try #require(value as? [[String: String]])
        let actual = rows.compactMap { $0["id"] }
        let control = ["---", "error", "info"]
        let reviewed = Self.reviewedFamilies.values.flatMap { $0 } + control
        #expect(Self.reviewedFamilies.count == 30)
        #expect(actual.count == Set(actual).count && reviewed.count == Set(reviewed).count)
        #expect(Set(actual) == Set(reviewed))
        if let output = ProcessInfo.processInfo.environment["FILICON_MERMAID_CATALOG_OUTPUT"] {
            let directory = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["registeredIDs": actual.sorted(), "families": Self.reviewedFamilies,
                "controlOrDiagnostic": control, "infoOutcome": "unsafeOutput"], options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appending(path: "reviewed-catalog.json"))
        }
    }

    @MainActor private final class CatalogDriver: MermaidRenderDriver {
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
