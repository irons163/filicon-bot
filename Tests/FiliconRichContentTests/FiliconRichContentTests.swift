import Foundation
import Testing
import CustomDump
import JavaScriptCore
@testable import FiliconRichContent

@Suite("Markdown content")
struct MarkdownContentTests {
    let parser = RichMarkdownParser()

    @Test(arguments: ["\n", "\r\n", "\r"])
    func markdownLineEndingsPreserveBlocksAndCodeExclusion(newline: String) throws {
        let lines = ["Intro", "", "```swift", "let x = 1", "```", "", "A | B", "--- | ---", "one | two", "", "$$", "x+y", "$$"]
        let blocks = parser.parse(lines.joined(separator: newline))
        expectNoDifference(blocks, [.prose("Intro\n"), .code(language: "swift", source: "let x = 1", isTerminated: true),
            .table(.init(headers: ["A", "B"], rows: [["one", "two"]])),
            .math(source: "x+y", mode: .display)])
        let nested = ["- Item", "", "        \\(hidden\\)", "        https://secret.example/code", "", "Outside \\(visible\\)"].joined(separator: newline)
        let masked = try #require(MarkdownCodeBlockRanges.maskingCodeLines(in: nested))
        #expect(!masked.contains("secret.example"))
        expectNoDifference(MarkdownInlineMath.protect(nested)?.formulas.map(\.source), ["visible"])
    }

    @Test func mixedLineEndingsKeepNestedCodeRangesAligned() throws {
        let mixed = "- Item\r\n\r        \\(hidden\\)\n        https://secret.example/code\r\n\nOutside \\(visible\\)"
        let normalized = "- Item\n\n        \\(hidden\\)\n        https://secret.example/code\n\nOutside \\(visible\\)"
        expectNoDifference(parser.parse(mixed), parser.parse(normalized))
        expectNoDifference(MarkdownCodeBlockRanges.find(in: mixed), MarkdownCodeBlockRanges.find(in: normalized))
        #expect(!(try #require(MarkdownCodeBlockRanges.maskingCodeLines(in: mixed))).contains("secret.example"))
        expectNoDifference(MarkdownInlineMath.protect(mixed)?.formulas.map(\.source), ["visible"])
    }

    @Test func proseAndExplicitMathAreOrdered() {
        expectNoDifference(parser.parse("before \\(x_1\\) after"), [.prose("before \\(x_1\\) after")])
        expectNoDifference(parser.parse("\\[x^2\\]"), [.math(source: "x^2", mode: .display)])
    }

    @Test func inlineMathKeepsHeadingsListsAndParagraphSyntaxTogether() {
        let source = "# **Area \\(x^2\\)**\n\n- [x] Read \\(y\\) and [reference][r].\n\n[r]: https://example.com"
        expectNoDifference(parser.parse(source), [.prose(source)])
    }

    @Test func mathInsideInlineCodeIsNotExtractedAsABlock() {
        for source in [#"`\(x\)` then \(y\)"#, #"``\[x\] `literal` `` after"#] {
            expectNoDifference(parser.parse(source), [.prose(source)])
        }
    }

    @Test func indentedCodeKeepsFormulaDelimitersAndBlankLinesLiteral() {
        let source = "Intro\n\n    \\(x\\)\n    \\[y\\]\n    $$\n\n    https://example.com/code\n\nAfter"
        expectNoDifference(parser.parse(source), [
            .prose("Intro\n"),
            .code(language: nil, source: "\\(x\\)\n\\[y\\]\n$$\n\nhttps://example.com/code", isTerminated: true),
            .prose("\nAfter")
        ])
    }

    @Test func tabAndMixedIndentProduceLiteralCode() {
        let source = "\talpha\n  \tbeta"
        expectNoDifference(parser.parse(source), [.code(language: nil, source: "alpha\nbeta", isTerminated: true)])
    }

    @Test func nestedCodeDoesNotBecomeMathOrConsumeLaterFormula() {
        let source = "- Item\n\n        \\[x\\]\n        \\(y\\)\n\nOutside \\(z\\)"
        expectNoDifference(parser.parse(source), [.prose(source)])
        guard case .protected(let protected) = MarkdownInlineMath.prepare(source) else { Issue.record("Expected outside formula"); return }
        expectNoDifference(protected.formulas.map(\.source), ["z"])
        #expect(protected.markdown.contains("\\[x\\]") && protected.markdown.contains("\\(y\\)"))
    }

    @Test(arguments: ["\n", "\r\n"])
    func nestedFencedCodeRetainsItsListAndOutsideContent(newline: String) {
        let source = ["- Item", "  ```swift", "  let value = \\(literal\\)", "  ```", "- Next", "", "Outside \\(visible\\)"].joined(separator: newline)
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        expectNoDifference(parser.parse(source), [.prose(normalized)])
        expectNoDifference(MarkdownInlineMath.protect(source)?.formulas.map(\.source), ["visible"])
        let unclosed = ["- Item", "  ```swift", "  \\(literal\\)", "- Next \\(visible\\)"].joined(separator: newline)
        expectNoDifference(MarkdownInlineMath.protect(unclosed)?.formulas.map(\.source), ["visible"])
        let masked = MarkdownCodeBlockRanges.maskingCodeLines(in: unclosed)
        #expect(masked?.contains("literal") == false)
        #expect(masked?.contains("visible") == true)
    }

    @Test func nestedFenceEndsBeforeFollowingTopLevelBlocks() {
        let source = "- Item\n  ```swift\n  content\n  ```\n\n$$\nx+y\n$$\n\n```text\noutside\n```"
        expectNoDifference(parser.parse(source), [.prose("- Item\n  ```swift\n  content\n  ```\n"),
            .math(source: "x+y", mode: .display), .code(language: "text", source: "outside", isTerminated: true)])
        let quoted = "> Quote\n> ```\n> \\(literal\\)\n> ```\n\nOutside \\(visible\\)"
        expectNoDifference(MarkdownInlineMath.protect(quoted)?.formulas.map(\.source), ["visible"])
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func emptyNestedFencesKeepListAndFollowingBlocks(newline: String) {
        let lines = ["- Item", "  ```swift", "  ```", "- Next", "", "$$", "x+y", "$$"]
        let source = lines.joined(separator: newline)
        expectNoDifference(parser.parse(source), [.prose("- Item\n  ```swift\n  ```\n- Next\n"), .math(source: "x+y", mode: .display)])
        let blocks = MarkdownCodeBlockRanges.find(in: source)
        #expect(blocks?.contains { $0.start == 1 && $0.end == 3 && $0.nested } == true)
        let multiple = "- Item\n  ```\n  ```\n  ~~~\n  ~~~\n- Next"
        expectNoDifference(parser.parse(multiple), [.prose(multiple)])
    }

    @Test func emptyTopLevelFenceRemainsTopLevelAndLiteralFencesStayLiteral() {
        expectNoDifference(parser.parse("```swift\n```\nAfter"), [.code(language: "swift", source: "", isTerminated: true), .prose("After")])
        let nestedInCode = "````text\n  ```swift\n  ```\n````"
        expectNoDifference(parser.parse(nestedInCode), [.code(language: "text", source: "  ```swift\n  ```", isTerminated: true)])
    }

    @Test func emptyFenceProbeDoesNotReclassifyHTMLOrTopLevelNeighbors() {
        let html = "<div>\n  ```\n  ```\n</div>\n\nAfter"
        #expect(MarkdownCodeBlockRanges.find(in: html)?.allSatisfy { !$0.nested } == true)
        let mixed = "```swift\n```\n\n- List\n  ~~~\n  ~~~\n- Next\n\n```text\n```"
        expectNoDifference(parser.parse(mixed), [.code(language: "swift", source: "", isTerminated: true),
            .prose("\n- List\n  ~~~\n  ~~~\n- Next\n"), .code(language: "text", source: "", isTerminated: true)])
    }

    @Test(arguments: ["-", "+", "*", "1.", "2)"])
    func emptyFenceAsFirstListItemRetainsFollowingContent(marker: String) {
        let indentation = String(repeating: " ", count: marker.count + 1)
        let next = marker == "1." ? "2." : marker == "2)" ? "3)" : marker
        let source = "\(marker) ```swift\n\(indentation)```\n\(next) Next \\(visible\\)\n\n$$\nx+y\n$$"
        expectNoDifference(parser.parse(source), [.prose("\(marker) ```swift\n\(indentation)```\n\(next) Next \\(visible\\)\n"),
            .math(source: "x+y", mode: .display)])
        #expect(MarkdownCodeBlockRanges.find(in: source)?.contains { $0.start == 0 && $0.end == 2 && $0.nested } == true)
        expectNoDifference(MarkdownInlineMath.protect(source)?.formulas.map(\.source), ["visible"])
    }

    @Test func outdentedFenceAfterEmptyListItemStartsTopLevelCode() {
        let source = "- ```swift\n```\nOutside\n```"
        expectNoDifference(parser.parse(source), [.prose("- ```swift"), .code(language: nil, source: "Outside", isTerminated: true)])
        #expect(MarkdownCodeBlockRanges.find(in: source)?.contains { $0.start == 0 && $0.end == 2 && $0.nested } == false)
        let ending = "- ```swift\n```"
        expectNoDifference(parser.parse(ending), [.prose("- ```swift"), .code(language: nil, source: "", isTerminated: false)])
    }

    @Test func singleDollarAndEscapedDelimiterStayProse() {
        #expect(parser.parse("It costs $5 and $x$ stays literal") == [.prose("It costs $5 and $x$ stays literal")])
        #expect(parser.parse(#"literal \\(not math\\)"#) == [.prose(#"literal \\(not math\\)"#)])
    }

    @Test func displayDollarBlocks() {
        #expect(parser.parse("$$\na+b\n$$") == [.math(source: "a+b", mode: .display)])
        #expect(parser.parse("$$a+b$$") == [.math(source: "a+b", mode: .display)])
        #expect(parser.parse("$$\nunclosed") == [.prose("$$\nunclosed")])
    }

    @Test func codeFencesTrackTerminationAndLanguage() {
        #expect(parser.parse("```swift extra\nlet x = 1\n```") == [.code(language: "swift", source: "let x = 1", isTerminated: true)])
        #expect(parser.parse("~~~~ js\nx()") == [.code(language: "js", source: "x()", isTerminated: false)])
    }

    @Test(arguments: ["    First | Second\n    --- | ---\n    one | two",
                      "    <https://example.com> | Detail\n    --- | ---",
                      "\tFirst | Second\n\t--- | ---\n\tone | two",
                      "# Heading | Detail\n--- | ---",
                      "> Quote | Detail\n--- | ---",
                      "- Item | Detail\n--- | ---",
                      "1. Item | Detail\n--- | ---",
                      "First | Second\n    --- | ---"])
    func blockSyntaxDoesNotBecomeATable(source: String) {
        if source.hasPrefix("    ") || source.hasPrefix("\t") {
            let code = source.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.hasPrefix("\t") ? String(line.dropFirst()) : String(line.dropFirst(4))
            }.joined(separator: "\n")
            expectNoDifference(parser.parse(source), [.code(language: nil, source: code, isTerminated: true)])
        } else {
            expectNoDifference(parser.parse(source), [.prose(source)])
        }
    }

    @Test func fenceIndentationKeepsIndentedCodeAndLiteralFenceText() {
        let indented = "    ```mermaid\n    graph LR\n    A --> B\n    ```"
        expectNoDifference(parser.parse(indented), [.code(language: nil, source: "```mermaid\ngraph LR\nA --> B\n```", isTerminated: true)])
        let source = "```swift\nfirst\n    ```\nsecond\n```"
        expectNoDifference(parser.parse(source), [.code(language: "swift", source: "first\n    ```\nsecond", isTerminated: true)])
        let invalidInfo = "```swift`extra\nsource\n```"
        #expect(!parser.parse(invalidInfo).contains { if case .code(language: "swift`extra", _, _) = $0 { true } else { false } })
    }

    @Test(arguments: [0, 1, 2, 3], ["\n", "\r\n"])
    func fencedCodeRemovesOnlyOpeningIndent(spaces: Int, newline: String) {
        let prefix = String(repeating: " ", count: spaces)
        let tabOutput = spaces == 0 ? "\tinside" : String(repeating: " ", count: 4 - spaces) + "inside"
        for marker in ["```", "~~~"] {
            let source = [prefix + marker + "swift", prefix + "one", String(repeating: " ", count: max(0, spaces - 1)) + "less",
                          prefix + "  more", "\tinside", "  ", prefix + marker].joined(separator: newline)
            expectNoDifference(parser.parse(source), [.code(language: "swift", source: ["one", "less", "  more", tabOutput,
                String(repeating: " ", count: max(0, 2 - spaces))].joined(separator: "\n"), isTerminated: true)])
            let unclosed = [prefix + marker + "swift", prefix + "one", prefix + "  more"].joined(separator: newline)
            expectNoDifference(parser.parse(unclosed), [.code(language: "swift", source: "one\n  more", isTerminated: false)])
        }
    }

    @Test func indentedMermaidFencePreservesRelativeDiagramIndentation() {
        let source = "  ```mermaid\n  mindmap\n    root((Team))\n      Build\n  ```"
        let blocks = parser.parse(source)
        guard case .mermaid(let diagramSource, _) = blocks.first else { Issue.record("Expected Mermaid block"); return }
        expectNoDifference(diagramSource, "mindmap\n  root((Team))\n    Build")
    }

    @Test func lightlyIndentedTablesAndFencesStillRender() {
        for spaces in 0...3 {
            let indent = String(repeating: " ", count: spaces)
            let table = "\(indent)Title | Value\n\(indent)--- | ---\nvalue | yes"
            expectNoDifference(parser.parse(table), [.table(.init(headers: ["Title", "Value"], rows: [["value", "yes"]]))])
            let fence = "\(indent)```swift\nlet value = 1\n\(indent)```"
            expectNoDifference(parser.parse(fence), [.code(language: "swift", source: "let value = 1", isTerminated: true)])
        }
        let autolink = "<https://example.com> | Value\n--- | ---\nx | y"
        expectNoDifference(parser.parse(autolink), [.table(.init(headers: ["<https://example.com>", "Value"], rows: [["x", "y"]]))])
    }

    @Test func mermaidFenceUsesNativeParser() {
        let blocks = parser.parse("```mermaid\nflowchart LR\nA[Start] --> B[Done]\n```")
        guard case .mermaid(_, .diagram(let diagram)) = blocks.first else { Issue.record("expected diagram"); return }
        #expect(diagram.kind == .flowchart)
        #expect(diagram.nodes.map(\.id) == ["A", "B"])
    }

    @Test func gfmTableAndEscapedPipe() {
        #expect(parser.parse("| Name | Value |\n| :--- | ---: |\n| a\\|b | 2 |") == [.table(.init(headers: ["Name", "Value"], rows: [["a|b", "2"]], alignments: [.left, .right]))])
    }

    @Test func tableAcceptsShortDelimitersAndPreservesAnEscapedFinalPipe() {
        let source = "Name | Value\n:-: | -:\nitem | ends with \\|"
        #expect(parser.parse(source) == [.table(.init(headers: ["Name", "Value"], rows: [["item", "ends with |"]], alignments: [.center, .right]))])
        let unclosed = "Name | Value\n--- | ---\nitem | ends with \\|"
        #expect(parser.parse(unclosed) == [.table(.init(headers: ["Name", "Value"], rows: [["item", "ends with |"]]))])
        let closed = "Name | Value\n--- | ---\nitem | ends with \\| |"
        #expect(parser.parse(closed) == [.table(.init(headers: ["Name", "Value"], rows: [["item", "ends with |"]]))])
        let evenEscapes = "Name | Value\n--- | ---\nitem | ends with \\\\|"
        #expect(parser.parse(evenEscapes) == [.table(.init(headers: ["Name", "Value"], rows: [["item", #"ends with \\"#]]))])
    }

    @Test func tableRejectsRepeatedAlignmentColons() {
        for delimiter in ["::--- | ---", "---:: | ---", ":---: | ::---:"] {
            let source = "A | B\n\(delimiter)"
            #expect(parser.parse(source) == [.prose(source)])
        }
    }

    @Test func tablePreservesEachColumnAlignment() {
        let source = "Default | Left | Center | Right\n- | :- | :-: | -:\na | b | c | d"
        #expect(parser.parse(source) == [.table(.init(headers: ["Default", "Left", "Center", "Right"],
            rows: [["a", "b", "c", "d"]], alignments: [.unspecified, .left, .center, .right]))])
        let short = MarkdownTable(headers: ["A", "B"], rows: [], alignments: [.right])
        #expect(short.alignments == [.right, .unspecified])
        #expect(short.alignment(at: -1) == .unspecified && short.alignment(at: 2) == .unspecified)
    }

    @Test func tablePadsShortPipeRowsAndPreservesExcessRowsAsProse() {
        let source = "A | B | C\n--- | :---: | ---:\n| one | two |\n| three |\n| four | five | six |\n| too | many | columns | kept |\nAfter"
        #expect(parser.parse(source) == [
            .table(.init(headers: ["A", "B", "C"], rows: [["one", "two", ""], ["three", "", ""], ["four", "five", "six"]],
                         alignments: [.unspecified, .center, .right])),
            .prose("| too | many | columns | kept |\nAfter")
        ])
    }

    @Test func tablePaddingIsBoundedAndRetainsRemainingInput() {
        let headers = Array(repeating: "H", count: 1_000).joined(separator: " | ")
        let delimiters = Array(repeating: "---", count: 1_000).joined(separator: " | ")
        let shortRows = Array(repeating: "| value |", count: 18).joined(separator: "\n")
        let blocks = parser.parse(headers + "\n" + delimiters + "\n" + shortRows)
        guard case .table(let table) = blocks.first, case .prose(let remainder) = blocks.last else {
            Issue.record("Expected a bounded table followed by the untouched remainder"); return
        }
        #expect(table.rows.count == 16)
        #expect(table.rows.allSatisfy { $0.count == 1_000 && $0.first == "value" })
        #expect(remainder == "| value |\n| value |")
    }

    @Test func tableStopsAtOtherMarkdownBlocksEvenWhenColumnCountMatches() {
        for tail in ["# Heading | note", "> Quote | note", "- Item | note", "1. Item | note", "```swift | note",
                     "# Heading | one | two", "> Quote | one | two", "- Item | one | two", "1. Item | one | two"] {
            let source = "A | B | C\n--- | --- | ---\n| first | row |\n" + tail
            let blocks = parser.parse(source)
            guard case .table(let table) = blocks.first else { Issue.record("Expected table"); continue }
            #expect(table.rows == [["first", "row", ""]])
            #expect(blocks.count == 2)
            if tail.hasPrefix("```") {
                guard case .code(let language, _, let terminated) = blocks.last else { Issue.record("Expected code fence"); continue }
                #expect(language == "swift" && !terminated)
            } else {
                #expect(blocks.last == .prose(tail))
            }
        }
    }

    @Test func tablePadsUnprefixedRowsWithAnUnescapedPipe() {
        let source = "A | B | C\n--- | --- | ---\none | two\nthree |\n\\#literal | value\n1.2 | price\n\nAfter"
        #expect(parser.parse(source) == [.table(.init(headers: ["A", "B", "C"], rows: [
            ["one", "two", ""], ["three", "", ""], ["\\#literal", "value", ""], ["1.2", "price", ""]])), .prose("\nAfter")])
        let escapedOnly = "A | B\n--- | ---\nonly \\| literal"
        #expect(parser.parse(escapedOnly) == [.table(.init(headers: ["A", "B"], rows: [["only | literal", ""]]))])
    }

    @Test func tableAcceptsRowsWithoutPipesAndStopsAtBlankOrOtherBlocks() {
        let source = "A | B\n--- | ---\nfirst | value\nsingle cell\nsecond\\|literal\n\nParagraph"
        #expect(parser.parse(source) == [.table(.init(headers: ["A", "B"], rows: [
            ["first", "value"], ["single cell", ""], ["second|literal", ""]])), .prose("\nParagraph")])
        for tail in ["# Heading", "> Quote", "- Item", "1. Item", "[ref]: /path", "```swift", "---", "* * *", "\\[x\\]", "$$x$$"] {
            let blocks = parser.parse("A | B\n--- | ---\nsingle cell\n" + tail)
            guard case .table(let table) = blocks.first else { Issue.record("Expected table"); continue }
            #expect(table.rows == [["single cell", ""]])
            #expect(blocks.count == 2)
        }
    }

    @Test func tableCellsMayStartWithLinksAndHashTags() {
        let source = "Name | State\n--- | ---\n[Docs](https://example.com) | active\n[link][ref] | pending\n#tag | ready\n#######seven | draft\n\n[ref]: https://example.org"
        #expect(parser.parse(source) == [.table(.init(headers: ["Name", "State"], rows: [
            ["[Docs](https://example.com)", "active"], ["[link][ref]", "pending"],
            ["#tag", "ready"], ["#######seven", "draft"]
        ])), .prose("\n[ref]: https://example.org")])
    }

    @Test func tableStopsBeforeReferenceDefinitionsAndRealHeadings() {
        for tail in ["[ref]: https://example.com | title", "[a\\]b]: /path | title", "# Heading | note", "###### Heading | note"] {
            let source = "A | B\n--- | ---\nfirst | row\n" + tail
            #expect(parser.parse(source) == [.table(.init(headers: ["A", "B"], rows: [["first", "row"]])), .prose(tail)])
        }
    }

    @Test func setextHeadingIsNotMistakenForTable() {
        #expect(parser.parse("Heading\n---") == [.prose("Heading\n---")])
    }
}

@Suite("Offline math")
struct OfflineMathTests {
    @Test func pinnedEngineEvaluatesInJavaScriptCoreWithoutABrowser() throws {
        let root = try #require(Bundle.module.url(forResource: "KaTeX", withExtension: nil))
        let script = try String(contentsOf: root.appendingPathComponent("katex.min.js"), encoding: .utf8)
        let context = try #require(JSContext())
        context.evaluateScript(script)
        #expect(context.exception == nil, "\(context.exception?.toString() ?? "none")")
        #expect(context.objectForKeyedSubscript("katex")?.objectForKeyedSubscript("version")?.toString() == "0.16.45")
        let output = context.evaluateScript("katex.renderToString('x', {output:'htmlAndMathml'})")?.toString()
        #expect(context.exception == nil, "\(context.exception?.toString() ?? "none")")
        #expect(output?.contains("katex-html") == true)
    }
    @Test func offlineFontsAndVerifiedStylesheetAreAvailable() {
        #expect(OfflineMathPresenter.stylesheet != nil)
        #expect(OfflineMathPresenter.stylesheet?.contains("data:font/woff2;base64,") == true)
        #expect(OfflineMathPresenter.stylesheet?.contains("url(fonts/") == false)
    }
    @Test func completeEngineHandlesMatricesAlignedEquationsAndMathAlphabets() {
        let sources = [
            #"\begin{pmatrix}a&b\\c&d\end{pmatrix}"#,
            #"\begin{aligned}f(x)&=\binom{n}{k}\\g(x)&=\operatorname{rank}(A)\end{aligned}"#,
            #"\underbrace{\mathbb{R}\times\mathcal{F}}_{\text{domain}}"#,
            #"\sqrt[3]{x}+\overset{!}{=}\left\lVert A\right\rVert"#,
        ]
        for source in sources {
            if case .fallback = OfflineMathPresenter().presentation(for: source, mode: .display) {
                Issue.record("The complete offline engine must typeset: \(source)")
            }
        }
    }

    @Test func supportedLatexBecomesSelfContainedMathML() {
        let result = OfflineMathPresenter().presentation(for: #"\frac{a_1}{\sqrt{2}}"#, mode: .display)
        guard case .rendered(let markup) = result else { Issue.record("expected KaTeX"); return }
        let value = markup.html
        #expect(value.contains("<math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"block\">"))
        #expect(value.contains("<mfrac>"))
        #expect(!value.lowercased().contains("script"))
        #expect(value.contains("katex-html"))
        #expect(!markup.hadParseError)
    }

    @Test func unsupportedUnsafeOrOversizedLatexFallsBackExactly() {
        for source in [#"\href{x}{y}"#, "x\u{0}y", String(repeating: "a", count: 16_385), "   "] {
            #expect(OfflineMathPresenter().presentation(for: source, mode: .inline) == .fallback(original: source))
        }
    }
}

@Suite("Native Mermaid")
struct MermaidTests {
    let parser = MermaidParser()

    @Test func commonFlowchart() {
        guard case .diagram(let diagram) = parser.parse("FLOWCHART LR\nA[Start] -->|ok| B((Done))") else { Issue.record("expected diagram"); return }
        #expect(diagram.kind == .flowchart)
        #expect(diagram.nodes == [.init(id: "A", label: "Start"), .init(id: "B", label: "Done")])
        #expect(diagram.edges == [.init(from: "A", to: "B", label: "ok")])
    }

    @Test func commonSequence() {
        guard case .diagram(let diagram) = parser.parse("sequenceDiagram\nparticipant A as Alice\nactor B as Bob\nA-->>B: Hello") else { Issue.record("expected diagram"); return }
        #expect(diagram.kind == .sequence)
        #expect(diagram.nodes.map(\.label) == ["Alice", "Bob"])
        #expect(diagram.edges == [.init(from: "A", to: "B", label: "Hello")])
    }

    @Test func commonStateWithBoundary() {
        guard case .diagram(let diagram) = parser.parse("stateDiagram-v2\n[*] --> Idle\nIdle --> [*]: stop") else { Issue.record("expected diagram"); return }
        #expect(diagram.kind == .state)
        #expect(diagram.nodes.map(\.id) == ["__state_boundary", "Idle"])
        #expect(diagram.edges.count == 2)
    }

    @Test func activeContentAndControlsAreRejected() {
        let inputs = ["flowchart LR\nA[<b>x</b>]", "flowchart LR\nclick A https://example.com", "flowchart LR\nA --> B\nlinkStyle 0 stroke:red", "flowchart LR\nA\u{0} --> B", "flowchart LR\nA[broken"]
        for source in inputs {
            guard case .fallback = parser.parse(source) else { Issue.record("accepted unsafe source: \(source)"); continue }
        }
    }

    @Test func limitsAreEnforced() {
        var limits = MermaidLimits(); limits.maximumNodes = 1; limits.maximumEdges = 1; limits.maximumLabelCharacters = 3
        let bounded = MermaidParser(limits: limits)
        for source in ["flowchart LR\nA --> B", "flowchart LR\nA[long]"] {
            guard case .fallback = bounded.parse(source) else { Issue.record("expected bounds fallback"); continue }
        }
    }

    @Test func unsupportedDiagramFallsBackWithOriginal() {
        let source = "pie\n\"A\" : 1"
        #expect(parser.parse(source) == .fallback(original: source, reason: "unsupported_diagram"))
    }
}

private enum FixtureError: Error { case failed }

private struct FixtureResolver: SafeLinkResolving {
    let values: [String: [ResolvedAddress]]
    var failing = false
    func resolve(host: String) async throws -> [ResolvedAddress] {
        if failing { throw FixtureError.failed }
        return values[host] ?? []
    }
}

private actor FixtureTransport: SafeLinkTransporting {
    nonisolated let supportsAddressPinning: Bool
    private var responses: [SafeLinkResponse]
    private var sent: [SafeLinkRequest] = []
    init(pinning: Bool = true, responses: [SafeLinkResponse]) { supportsAddressPinning = pinning; self.responses = responses }
    func send(_ request: SafeLinkRequest) async throws -> SafeLinkResponse {
        sent.append(request)
        guard !responses.isEmpty else { throw FixtureError.failed }
        return responses.removeFirst()
    }
    func requests() -> [SafeLinkRequest] { sent }
}

private actor RacingTransport: SafeLinkTransporting {
    nonisolated let supportsAddressPinning = true
    let address: ResolvedAddress
    private var callCount = 0
    init(address: ResolvedAddress) { self.address = address }
    func send(_ request: SafeLinkRequest) async throws -> SafeLinkResponse {
        callCount += 1
        let call = callCount
        if call == 1 { try await Task.sleep(for: .milliseconds(40)) }
        let title = call == 1 ? "stale" : "fresh"
        return .init(statusCode: 200, headers: ["Content-Type": "text/html"], body: Data("<title>\(title)</title>".utf8), connectedAddress: address)
    }
}

@Suite("Safe link metadata")
struct SafeLinkTests {
    let publicV4 = SafeLinkMetadataClient.parseIPAddress("8.8.8.8")!
    let secondV4 = SafeLinkMetadataClient.parseIPAddress("1.1.1.1")!

    func response(_ body: String, address: ResolvedAddress? = nil, status: Int = 200, headers: [String: String] = ["Content-Type": "text/html; charset=utf-8"]) -> SafeLinkResponse {
        .init(statusCode: status, headers: headers, body: Data(body.utf8), connectedAddress: address ?? publicV4)
    }

    @Test func publicAddressClassificationRejectsPrivateAndReservedRanges() {
        #expect(SafeLinkMetadataClient.isPublic(publicV4))
        for host in ["0.0.0.0", "10.0.0.1", "100.64.0.1", "127.0.0.1", "169.254.1.1", "172.16.0.1", "192.0.0.9", "192.168.1.1", "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "224.0.0.1"] {
            #expect(!SafeLinkMetadataClient.isPublic(SafeLinkMetadataClient.parseIPAddress(host)!))
        }
    }

    @Test func ipv6ClassificationRejectsLocalReservedAndTunneledPrivate() {
        #expect(SafeLinkMetadataClient.isPublic(SafeLinkMetadataClient.parseIPAddress("2606:4700:4700::1111")!))
        for host in ["::", "::1", "fc00::1", "fe80::1", "fec0::1", "ff02::1", "2001:db8::1", "2001:20::1", "3fff::1", "::ffff:10.0.0.1", "64:ff9b::0a00:0001", "2002:0a00:0001::"] {
            #expect(!SafeLinkMetadataClient.isPublic(SafeLinkMetadataClient.parseIPAddress(host)!))
        }
    }

    @Test func rejectsSchemesCredentialsLocalAndMixedDNS() async {
        let resolver = FixtureResolver(values: ["mixed.example": [publicV4, SafeLinkMetadataClient.parseIPAddress("127.0.0.1")!]])
        let client = SafeLinkMetadataClient(resolver: resolver, transport: FixtureTransport(responses: []))
        for url in ["file:///tmp/a", "http://example.com", "https://user:pass@example.com", "https://localhost/x", "https://printer", "https://service.lan", "https://mixed.example"] {
            do { _ = try await client.metadata(for: URL(string: url)!); Issue.record("accepted \(url)") }
            catch { #expect((error as? SafeLinkError) == .invalidURL || (error as? SafeLinkError) == .forbiddenHost) }
        }
    }

    @Test func requiresPinnedTransportAndMatchingPeer() async {
        let resolver = FixtureResolver(values: ["example.com": [publicV4]])
        let unavailable = SafeLinkMetadataClient(resolver: resolver, transport: FixtureTransport(pinning: false, responses: []))
        do { _ = try await unavailable.metadata(for: URL(string: "https://example.com")!); Issue.record("expected rejection") }
        catch { #expect((error as? SafeLinkError) == .addressPinningUnavailable) }

        let mismatch = SafeLinkMetadataClient(resolver: resolver, transport: FixtureTransport(responses: [response("<title>x</title>", address: secondV4)]))
        do { _ = try await mismatch.metadata(for: URL(string: "https://example.com")!); Issue.record("expected rejection") }
        catch { #expect((error as? SafeLinkError) == .connectedAddressMismatch) }
    }

    @Test func redirectReResolvesAndPreservesHTTPS() async throws {
        let resolver = FixtureResolver(values: ["a.example": [publicV4], "b.example": [secondV4]])
        let transport = FixtureTransport(responses: [response("", status: 302, headers: ["Location": "https://b.example/final"]), response("<title>Final</title>", address: secondV4)])
        let value = try await SafeLinkMetadataClient(resolver: resolver, transport: transport).metadata(for: URL(string: "https://a.example")!)
        #expect(value.url == URL(string: "https://b.example/final")!)
        #expect(await transport.requests().map(\.approvedAddresses) == [[publicV4], [secondV4]])
    }

    @Test func redirectDowngradeAndLimitAreRejected() async {
        let resolver = FixtureResolver(values: ["example.com": [publicV4]])
        let downgrade = FixtureTransport(responses: [response("", status: 302, headers: ["Location": "http://example.com"] )])
        do { _ = try await SafeLinkMetadataClient(resolver: resolver, transport: downgrade).metadata(for: URL(string: "https://example.com")!); Issue.record("expected downgrade") }
        catch { #expect((error as? SafeLinkError) == .redirectDowngrade) }

        var policy = SafeLinkPolicy(); policy.maximumRedirects = 0
        let limited = FixtureTransport(responses: [response("", status: 302, headers: ["Location": "/next"] )])
        do { _ = try await SafeLinkMetadataClient(resolver: resolver, transport: limited, policy: policy).metadata(for: URL(string: "https://example.com")!); Issue.record("expected limit") }
        catch { #expect((error as? SafeLinkError) == .redirectLimit) }
    }

    @Test func bodyDeclaredLengthAndContentTypeAreBounded() async {
        let resolver = FixtureResolver(values: ["example.com": [publicV4]])
        var policy = SafeLinkPolicy(); policy.maximumBodyBytes = 8
        let cases: [(SafeLinkResponse, SafeLinkError)] = [(response("x", headers: ["Content-Type": "text/html", "Content-Length": "9"]), .responseTooLarge), (response("123456789"), .responseTooLarge), (response("x", headers: ["Content-Type": "application/json"]), .unsupportedContentType)]
        for (fixture, expected) in cases {
            let client = SafeLinkMetadataClient(resolver: resolver, transport: FixtureTransport(responses: [fixture]), policy: policy)
            do { _ = try await client.metadata(for: URL(string: "https://example.com")!); Issue.record("expected rejection") }
            catch { #expect((error as? SafeLinkError) == expected) }
        }
    }

    @Test func extractsSanitizesBoundsAndValidatesImage() async throws {
        let resolver = FixtureResolver(values: ["example.com": [publicV4], "cdn.example": [secondV4]])
        let html = """
        <meta content="A &amp; <b>title</b>" property="og:title">
        <meta content="  useful   summary " name="description">
        <meta content="https://cdn.example/image.png" property="og:image">
        """
        var policy = SafeLinkPolicy(); policy.maximumTitleCharacters = 7
        let value = try await SafeLinkMetadataClient(resolver: resolver, transport: FixtureTransport(responses: [response(html)]), policy: policy).metadata(for: URL(string: "https://example.com/page")!)
        #expect(value.title == "A & tit")
        #expect(value.summary == "useful summary")
        #expect(value.imageURL == URL(string: "https://cdn.example/image.png")!)
    }

    @Test func cacheForceRefreshAndInvalidation() async throws {
        let resolver = FixtureResolver(values: ["example.com": [publicV4]])
        let transport = FixtureTransport(responses: [response("<title>one</title>"), response("<title>two</title>"), response("<title>three</title>")])
        let client = SafeLinkMetadataClient(resolver: resolver, transport: transport)
        let url = URL(string: "https://example.com/#fragment")!
        #expect(try await client.metadata(for: url).title == "one")
        #expect(await transport.requests().first?.url.fragment == nil)
        #expect(try await client.metadata(for: URL(string: "https://example.com/")!).title == "one")
        #expect(try await client.metadata(for: url, forceRefresh: true).title == "two")
        await client.invalidate(url)
        #expect(try await client.metadata(for: url).title == "three")
        #expect(await transport.requests().count == 3)
    }

    @Test func slowerGenerationCannotOverwriteForcedRefresh() async throws {
        let resolver = FixtureResolver(values: ["example.com": [publicV4]])
        let client = SafeLinkMetadataClient(resolver: resolver, transport: RacingTransport(address: publicV4))
        let url = URL(string: "https://example.com")!
        async let stale = client.metadata(for: url)
        try await Task.sleep(for: .milliseconds(10))
        #expect(try await client.metadata(for: url, forceRefresh: true).title == "fresh")
        #expect(try await stale.title == "stale")
        #expect(try await client.metadata(for: url).title == "fresh")
    }

    @Test func invalidPolicyDoesNotTrap() async {
        var policy = SafeLinkPolicy(); policy.maximumRedirects = -1
        let client = SafeLinkMetadataClient(resolver: FixtureResolver(values: [:]), transport: FixtureTransport(responses: []), policy: policy)
        do { _ = try await client.metadata(for: URL(string: "https://example.com")!); Issue.record("expected invalid policy") }
        catch { #expect((error as? SafeLinkError) == .invalidPolicy) }
    }
}
