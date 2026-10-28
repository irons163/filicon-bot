import AppKit
import Foundation
import Testing
@testable import FiliconRichContent

@MainActor @Suite("Complex offline diagram grammar", .serialized, .timeLimit(.minutes(1)))
struct MermaidComplexGrammarTests {
    private static let sources: [String: String] = [
        "sequence-arrows": """
        sequenceDiagram
          participant A as Client
          participant B as Server
          A->>B: Request
          B-->>A: Response
          A-xB: Abort
          A-)B: Async request
          B--xA: Closed
          B--)A: Async result
        """,
        "flowchart-shapes": """
        flowchart TD
          A@{ shape: cloud, label: "Cloud" } --> B@{ shape: bolt, label: "Signal" }
          B --> C@{ shape: docs, label: "Documents" }
          C --> D@{ shape: database, label: "Data" }
          D --> E@{ shape: diamond, label: "Ready?" }
          E --> F@{ shape: hex, label: "Review" }
        """,
        "flowchart-unicode": """
        flowchart LR
          A["**交付**<br/>Line two"] -->|"Ready / 完成"| B["部署 ✓"]
        """,
        "class-relationships": """
        classDiagram
          class Delivery
          class Owner
          class Request
          class Audit
          Owner "1" *-- "many" Delivery : owns
          Delivery o-- Request : includes
          Delivery ..> Audit : uses
        """,
        "gitgraph-tags": """
        gitGraph
          commit id: "plan" tag: "v1"
          branch feature
          commit id: "build"
          checkout main
          commit id: "review" type: HIGHLIGHT
          merge feature tag: "release"
        """,
        "styled-flow": """
        flowchart LR
          A[Review] --> B[Delivery]
          classDef done fill:#daf5df,stroke:#20803a,stroke-width:2px,color:#123456
          class B done
          style A fill:#ffe4a3,stroke:#a46b00,stroke-width:3px
          linkStyle 0 stroke:#b34132,stroke-width:2px
        """,
        "sequence-numbers": """
        sequenceDiagram
          autonumber
          actor User
          participant API
          User->>+API: Start delivery
          rect rgb(230, 240, 255)
            API-->>User: Progress
          end
          API-->>-User: Done
        """,
        "pie-data": """
        pie showData
          title Delivery
          "Done" : 35
          "Waiting" : 15
        """,
        "gantt-marker": """
        gantt
          title Delivery
          dateFormat YYYY-MM-DD
          todayMarker stroke-width:3px,stroke:#ff0000
          section Work
          Build :a, 2026-09-01, 3d
          Review :after a, 2d
        """,
        "sequence-notes": """
        sequenceDiagram
          participant A as Alice
          participant B as Bob
          Note left of A: Prepare delivery
          A->>B: Request
          Note over A,B: Please review
          B-->>A: Done
        """,
        "state-choice": """
        stateDiagram-v2
          state choice <<choice>>
          state finished <<fork>>
          [*] --> choice
          choice --> Review: not ready
          choice --> finished: ready
          finished --> Delivery
          finished --> Audit
          Delivery --> [*]
          Audit --> [*]
        """,
        "sequence": """
        sequenceDiagram
          actor User
          participant API
          participant Worker
          User->>API: Submit delivery
          activate API
          loop Until ready
            API->>Worker: Poll status
            Worker-->>API: Pending
          end
          par Notify user
            API-->>User: Delivery ready
          and Audit
            API->>Worker: Save receipt
          end
          deactivate API
        """,
        "flowchart": """
        flowchart TD
          subgraph Delivery[Delivery pipeline]
            direction LR
            A@{ shape: stadium, label: "Start" } --> B{Ready?}
            B -->|yes| C[(Storage)]
            B -.->|no| D[[Review]]
          end
          C ==> E((Done))
        """,
        "classes": """
        classDiagram
          namespace Delivery {
            class Request {
              +String id
              +validate() bool
            }
            class Result {
              +String status
            }
          }
          Request "1" --> "1" Result : produces
        """,
        "gantt": """
        gantt
          title Delivery schedule
          dateFormat YYYY-MM-DD
          excludes weekends
          section Planning
          Review :done, a, 2026-09-01, 2d
          Approval :milestone, b, after a, 0d
          section Release
          Build :active, c, after b, 3d
          Deploy :crit, after c, 1d
        """,
        "entity": """
        erDiagram
          CUSTOMER ||--o{ ORDER : places
          ORDER ||--|{ LINE_ITEM : contains
          CUSTOMER {
            string id PK "Customer ID"
            string name
          }
          ORDER {
            int id PK
            string customerId FK
            date createdAt
          }
          LINE_ITEM {
            int orderId FK
            int productId FK
            int quantity
          }
        """,
        "state": """
        stateDiagram-v2
          [*] --> New
          state Delivery {
            [*] --> Building
            Building --> Checking: ready
            Checking --> [*]: approved
          }
          New --> Delivery: submit
          Delivery --> [*]
          note right of Delivery
            Delivery can be reviewed
          end note
        """
    ]

    @Test(arguments: ["sequence", "flowchart", "classes", "gantt", "entity", "state", "styled-flow", "sequence-numbers", "pie-data", "gantt-marker", "sequence-notes", "state-choice", "sequence-arrows", "flowchart-shapes", "flowchart-unicode", "class-relationships", "gitgraph-tags"], [MermaidTheme.light, .dark])
    func validComplexGrammarRenders(kind: String, theme: MermaidTheme) async throws {
        _ = NSApplication.shared
        let driver = CaptureDriver(), renderer = OfflineMermaidRenderer(driver: driver)
        defer { renderer.shutdown() }
        let result = try await renderer.render(source: try #require(Self.sources[kind]), theme: theme)
        if let output = ProcessInfo.processInfo.environment["FILICON_MERMAID_COMPLEX_OUTPUT"], let raw = driver.raw {
            let root = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: root.appending(path: "\(kind)-\(theme.rawValue).svg"))
        }
        guard case .rendered(let svg) = result else { Issue.record("Expected \(kind) \(theme.rawValue): \(result)"); return }
        #expect(svg.width > 0 && svg.height > 0)
        #expect(MermaidSVG.validated(svg.markup) == svg)
    }
    @MainActor private final class CaptureDriver: MermaidRenderDriver {
        let base = MermaidWebRenderDriver()
        var raw: String?
        func start(source: String, theme: MermaidTheme, completion: @escaping @MainActor (Result<String, MermaidEngineFailure>) -> Void) {
            base.start(source: source, theme: theme) { [weak self] result in
                if case .success(let value) = result { self?.raw = value }
                completion(result)
            }
        }
        func cancel() { base.cancel() }
    }
}
