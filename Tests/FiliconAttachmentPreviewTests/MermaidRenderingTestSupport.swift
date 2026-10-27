import AppKit
import Testing
import WebKit
@testable import Filicon

func mermaidGrammarFixture(_ kind: String) -> String? {
    switch kind {
    case "journey": "journey\ntitle Delivery\nsection Planning\nDesign: 5: Designer\nBuild: 3: Engineer"
    case "timeline": "timeline\ntitle Delivery\n2026 : Design : Build\n2027 : Review"
    case "quadrantChart": "quadrantChart\ntitle Delivery priorities\nx-axis Low effort --> High effort\ny-axis Low value --> High value\nquadrant-1 Plan\nquadrant-2 Deliver\nquadrant-3 Ignore\nquadrant-4 Review\nDesign: [0.25, 0.75]\nBuild: [0.75, 0.75]"
    case "requirementDiagram": "requirementDiagram\nrequirement delivery {\nid: 1\ntext: Ready for delivery\nrisk: low\nverifymethod: test\n}\nelement build {\ntype: project\ndocref: Delivery\n}\nbuild - satisfies -> delivery"
    case "gitGraph": "gitGraph\ncommit id: \"Design\"\nbranch prototype\ncommit id: \"Review\"\ncheckout main\nmerge prototype id: \"Delivery\""
    case "xychart": "xychart-beta\ntitle \"Delivery\"\nx-axis [Plan, Build, Review]\ny-axis \"Tasks\" 0 --> 10\nbar [3, 7, 5]\nline [2, 6, 8]"
    case "sankey": "sankey-beta\nDelivery,Build,5\nDelivery,Review,3\nBuild,Release,5\nReview,Release,3"
    case "block": "block-beta\ncolumns 3\ndesign[\"Delivery design\"] build[\"Build\"] review[\"Review\"]\ndesign --> build\nbuild --> review"
    case "packet": "packet-beta\n0-7: \"Delivery\"\n8-15: \"Kind\"\n16-31: \"Length\""
    case "kanban": "kanban\n  planned[Planned]\n    design[Delivery design]\n  active[In progress]\n    build[Delivery build]\n  complete[Complete]\n    review[Delivery review]"
    case "C4Context": "C4Context\ntitle Delivery\nPerson(reviewer, \"Reviewer\", \"Checks delivery\")\nSystem(service, \"Delivery service\", \"Queues jobs\")\nRel(reviewer, service, \"Reviews\")"
    case "architecture": "architecture-beta\ngroup delivery(cloud)[Delivery]\nservice api(server)[API] in delivery\nservice store(database)[Storage] in delivery\napi:R -- L:store"
    case "radar": "radar-beta\ntitle Delivery\naxis quality[\"Quality\"], pace[\"Pace\"], clarity[\"Clarity\"]\ncurve plan[\"Plan\"]{4, 3, 5}\ncurve actual[\"Actual\"]{3, 4, 4}\nmax 5\nmin 0"
    case "treemap": "treemap-beta\n\"Delivery\"\n  \"Design\": 6\n  \"Build\": 10\n  \"Review\": 4"
    case "venn": "venn-beta\ntitle Delivery\nset Design\nset Build\nset Review\nunion Design,Build[\"Prototype\"]\nunion Design,Build,Review[\"Ready\"]"
    case "cynefin": "cynefin-beta\ntitle Delivery\ncomplex\n  \"Investigate\"\ncomplicated\n  \"Review\"\nclear\n  \"Release\"\nchaotic\n  \"Recover\"\nconfusion\n  \"Route\""
    case "swimlane": "swimlane-beta LR\nsubgraph planning[Delivery planning]\n  draft[Design]\nend\nsubgraph team[Team]\n  build[Build]\n  review[Review]\nend\ndraft --> build --> review"
    case "treeView": "treeView-beta\n├── Delivery/\n│   ├── design.txt\n│   └── review.txt\n└── release.txt"
    case "ishikawa": "ishikawa-beta\n    Delivery\n    Process\n        Review delay\n    People\n        Missing context\n    Equipment\n        Build queue"
    case "wardley": "wardley-beta\ntitle Delivery\nanchor User [0.95, 0.5]\ncomponent Delivery [0.6, 0.4]\ncomponent Storage [0.3, 0.8]\nUser -> Delivery\nDelivery -> Storage\nevolve Delivery 0.7"
    case "eventmodeling": "eventmodeling\ntf 01 ui Delivery\ntf 02 cmd Review\ntf 03 evt Released"
    case "railroad": "railroad-beta\ntitle Delivery\ndelivery = sequence(nonterminal(\"task\"), choice(terminal(\"Release\"), terminal(\"Wait\")));\ntask = terminal(\"Review\");"
    case "railroadEbnf": "railroad-ebnf-beta\ntitle \"Delivery\"\ndelivery = task, [\"Release\"];\ntask = \"Review\";"
    case "railroadAbnf": "railroad-abnf-beta\ntitle \"Delivery\"\ndelivery = task [ \"Release\" ] ;\ntask = \"Review\" ;"
    case "railroadPeg": "railroad-peg-beta\ntitle \"Delivery\"\ndelivery <- task (\"Release\" / \"Wait\")? ;\ntask <- \"Review\" ;"
    case "flowchart-elk": "flowchart-elk LR\nA[Delivery] --> B[Ready]"
    case "info": "info"
    default: nil
    }
}

@MainActor func mermaidDescendants(in view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + mermaidDescendants(in: $0) }
}

@MainActor func waitForMermaidSVG(in host: NSView, layout: () -> Void = {}) async throws -> MermaidSVGNativeView {
    for _ in 0..<160 {
        layout()
        if let view = ([host] + mermaidDescendants(in: host)).compactMap({ $0 as? MermaidSVGNativeView }).first,
           let value = try? await view.callAsyncJavaScript("""
            const image = document.getElementById('filicon-host-image');
            return !!image && getComputedStyle(image).visibility === 'visible' && image.firstElementChild?.tagName === 'svg';
            """, arguments: [:], in: nil, contentWorld: .defaultClient), value as? Bool == true {
            return view
        }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw MermaidRenderingTestFailure.notReady
}

@MainActor func captureMermaidSVG(_ webView: WKWebView, name: String) async throws -> NSBitmapImageRep {
    let snapshot = try await webView.takeSnapshot(configuration: nil)
    let bitmap = try #require(snapshot.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    #expect(png.count > 500)
    if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
        let directory = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appending(path: "\(name).png"))
    }
    return bitmap
}

@MainActor func captureMermaidHost(_ host: NSView, webView: WKWebView, name: String) async throws -> NSBitmapImageRep {
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let image = try await webView.takeSnapshot(configuration: nil)
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let scale = NSAffineTransform()
    scale.scaleX(by: Double(bitmap.pixelsWide) / host.bounds.width / context.cgContext.ctm.a,
        yBy: Double(bitmap.pixelsHigh) / host.bounds.height / context.cgContext.ctm.d)
    scale.concat()
    var rectangle = host.convert(webView.bounds, from: webView)
    if host.isFlipped { rectangle.origin.y = host.bounds.height - rectangle.maxY }
    image.draw(in: rectangle, from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    #expect(png.count > 500)
    if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
        let directory = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appending(path: "\(name).png"))
    }
    return bitmap
}

private enum MermaidRenderingTestFailure: Error { case notReady }
