import Foundation

/// CommonMark line endings. Swift represents CRLF as one Character, so a
/// comparison against LF alone does not split Windows-formatted messages.
enum MarkdownLines {
    static func isEnding(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }

    static func split(_ source: String) -> [Substring] {
        source.split(omittingEmptySubsequences: false, whereSeparator: isEnding)
    }
}

public enum MathMode: Sendable, Equatable { case inline, display }

public struct MarkdownTable: Sendable, Equatable {
    public enum Alignment: Sendable, Equatable { case unspecified, left, center, right }
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [Alignment]
    public let referenceDefinitions: [String]
    public init(headers: [String], rows: [[String]], alignments: [Alignment] = [], referenceDefinitions: [String] = []) {
        self.headers = headers; self.rows = rows
        self.alignments = headers.indices.map { $0 < alignments.count ? alignments[$0] : .unspecified }
        self.referenceDefinitions = referenceDefinitions
    }
    public func alignment(at column: Int) -> Alignment {
        guard alignments.indices.contains(column) else { return .unspecified }
        return alignments[column]
    }
}

public enum RichMarkdownBlock: Sendable, Equatable {
    case prose(String)
    case code(language: String?, source: String, isTerminated: Bool)
    case math(source: String, mode: MathMode)
    case table(MarkdownTable)
    case mermaid(source: String, presentation: MermaidPresentation)
}

/// Source lines classified as code by Foundation's block parser. Line bounds
/// are zero-based and end-exclusive; nested blocks retain their container.
public enum MarkdownCodeBlockRanges {
    public struct Block: Sendable, Hashable {
        public let start: Int
        public let end: Int
        public let nested: Bool
    }

    public static func find(in source: String) -> [Block]? {
        guard let parsed = try? AttributedString(markdown: source,
            options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: true)) else { return nil }
        let lineCount = MarkdownLines.split(source).count
        var blocks: [Block] = [], seen: Set<Block> = [], nonCodeStarts: Set<Int> = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            guard components.contains(where: { if case .codeBlock = $0.kind { true } else { false } }) else {
                if let position = run.markdownSourcePosition { nonCodeStarts.insert(position.startLine - 1) }
                continue
            }
            guard let position = run.markdownSourcePosition else { return nil }
            let start = position.startLine - 1
            let end = position.endColumn == 0 ? position.endLine - 1 : position.endLine
            guard start >= 0, end > start, end <= lineCount else { return nil }
            let nested = components.contains {
                switch $0.kind { case .listItem, .blockQuote: true; default: false }
            }
            let block = Block(start: start, end: end, nested: nested)
            if seen.insert(block).inserted { blocks.append(block) }
        }
        // Foundation may extend an unterminated nested code block's source
        // position onto the next sibling. Stop before that sibling's actual
        // presentation run so its text remains visible to later scanners.
        let starts = nonCodeStarts.sorted()
        let adjusted = blocks.map { block in
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] <= block.start { low = middle + 1 } else { high = middle }
            }
            let end = low < starts.count ? min(block.end, starts[low]) : block.end
            return Block(start: block.start, end: end, nested: block.nested)
        }
        return adjusted + emptyNestedFences(in: source, known: adjusted)
    }

    /// Foundation omits empty code runs. Insert temporary content into adjacent
    /// fence pairs and ask the same parser whether each pair belongs to a list.
    /// The probe is never rendered, persisted, or used as source content.
    private static func emptyNestedFences(in source: String, known: [Block]) -> [Block] {
        let lines = MarkdownLines.split(source).map(String.init)
        guard lines.count > 1 else { return [] }
        var coverage = Array(repeating: 0, count: lines.count + 1)
        for block in known { coverage[block.start] += 1; coverage[block.end] -= 1 }
        var covered = Array(repeating: false, count: lines.count), depth = 0
        for index in lines.indices { depth += coverage[index]; covered[index] = depth > 0 }
        func fence(_ line: String) -> (indent: Int, marker: Character, count: Int, info: String)? {
            let indentation = line.prefix { $0 == " " }
            guard indentation.count <= 3 else { return nil }
            let rest = line.dropFirst(indentation.count)
            guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
            let count = rest.prefix { $0 == marker }.count
            guard count >= 3 else { return nil }
            let info = String(rest.dropFirst(count)).trimmingCharacters(in: .whitespaces)
            guard marker != "`" || !info.contains("`") else { return nil }
            return (indentation.count, marker, count, info)
        }
        func listFence(_ line: String) -> (indent: Int, marker: Character, count: Int, info: String)? {
            guard let prefix = line.range(of: #"^ {0,3}(?:[-+*]|[0-9]{1,9}[.)]) {1,4}(?=[`~]{3})"#,
                                          options: .regularExpression),
                  let value = fence(String(line[prefix.upperBound...])) else { return nil }
            return (line[prefix].count + value.indent, value.marker, value.count, value.info)
        }
        var probeLines: [String] = [], originalLine: [Int] = [], inserted: [Int: Int] = [:]
        var index = 0
        let token = "FILICONEMPTYFENCE" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        while index < lines.count {
            probeLines.append(lines[index]); originalLine.append(index)
            let listOpening = listFence(lines[index])
            if index + 1 < lines.count, !covered[index], !covered[index + 1],
               let open = fence(lines[index]) ?? listOpening, let close = fence(lines[index + 1]),
               open.marker == close.marker, close.count >= open.count, close.info.isEmpty,
               listOpening.map({ close.indent >= $0.indent }) ?? true {
                inserted[probeLines.count] = index
                probeLines.append(String(repeating: " ", count: open.indent) + token)
                originalLine.append(index)
                index += 1
                probeLines.append(lines[index]); originalLine.append(index)
            }
            index += 1
        }
        guard !inserted.isEmpty,
              let parsed = try? AttributedString(markdown: probeLines.joined(separator: "\n"),
                  options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: true)) else { return [] }
        var result: Set<Block> = []
        for run in parsed.runs {
            guard String(parsed[run.range].characters).contains(token),
                  let position = run.markdownSourcePosition,
                  originalLine.indices.contains(position.startLine - 1),
                  let components = run.presentationIntent?.components,
                  components.contains(where: { if case .codeBlock = $0.kind { true } else { false } }),
                  components.contains(where: { if case .listItem = $0.kind { true } else { false } }) else { continue }
            let start = originalLine[position.startLine - 1]
            guard inserted[position.startLine] == start else { continue }
            result.insert(Block(start: start, end: start + 2, nested: true))
        }
        return result.sorted { $0.start < $1.start }
    }

    /// Never scan literal code lines for automatically fetched link previews.
    public static func maskingCodeLines(in source: String) -> String? {
        guard let blocks = find(in: source) else { return nil }
        var lines = MarkdownLines.split(source).map(String.init)
        for block in blocks { for index in block.start..<block.end { lines[index] = "" } }
        return lines.joined(separator: "\n")
    }
}

public struct RichMarkdownParser: Sendable {
    public init() {}

    public func parse(_ markdown: String) -> [RichMarkdownBlock] {
        let lines = MarkdownLines.split(markdown).map(String.init)
        let hasIndentedLine = lines.contains(where: Self.hasCodeIndent)
        let needsCodeRanges = hasIndentedLine || markdown.contains("```") || markdown.contains("~~~")
        let codeRanges = needsCodeRanges ? (MarkdownCodeBlockRanges.find(in: markdown) ?? []) : []
        let nestedBlocks = Dictionary(codeRanges.filter(\.nested).map { ($0.start, $0) },
                                      uniquingKeysWith: { $0.end >= $1.end ? $0 : $1 })
        let indentedBlocks = Dictionary(codeRanges
            .filter { !$0.nested }.map { ($0.start, $0) }, uniquingKeysWith: { $0.end >= $1.end ? $0 : $1 })
        var result: [RichMarkdownBlock] = []
        var prose: [String] = []
        func flush() {
            guard !prose.isEmpty else { return }
            result.append(contentsOf: parseMath(in: prose.joined(separator: "\n")))
            prose.removeAll(keepingCapacity: true)
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if let nested = nestedBlocks[index] {
                // Keep container syntax intact for Foundation's prose layout;
                // do not reinterpret a nested fence as a top-level block.
                prose.append(contentsOf: lines[nested.start..<nested.end])
                index = nested.end; continue
            }
            if let code = indentedBlocks[index], Self.hasCodeIndent(line) {
                flush()
                let text = lines[code.start..<code.end].map(Self.removingCodeIndent).joined(separator: "\n")
                result.append(.code(language: nil, source: text, isTerminated: true))
                index = code.end; continue
            }
            if let fence = openingFence(line) {
                flush()
                var body: [String] = []
                var cursor = index + 1
                while cursor < lines.count, !isClosingFence(lines[cursor], marker: fence.marker) {
                    body.append(Self.removingFenceIndent(lines[cursor], columns: fence.indentation)); cursor += 1
                }
                let terminated = cursor < lines.count
                let source = body.joined(separator: "\n")
                if terminated, fence.language?.lowercased() == "mermaid" {
                    result.append(.mermaid(source: source, presentation: MermaidParser().parse(source)))
                } else {
                    result.append(.code(language: fence.language, source: source, isTerminated: terminated))
                }
                index = terminated ? cursor + 1 : lines.count
                continue
            }
            if line.trimmingCharacters(in: .whitespaces) == "$$" {
                var cursor = index + 1
                var body: [String] = []
                while cursor < lines.count, lines[cursor].trimmingCharacters(in: .whitespaces) != "$$" {
                    body.append(lines[cursor]); cursor += 1
                }
                if cursor < lines.count {
                    flush(); result.append(.math(source: body.joined(separator: "\n"), mode: .display))
                    index = cursor + 1; continue
                }
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"), trimmed.count >= 4 {
                let start = trimmed.index(trimmed.startIndex, offsetBy: 2)
                let end = trimmed.index(trimmed.endIndex, offsetBy: -2)
                if start < end {
                    flush(); result.append(.math(source: String(trimmed[start..<end]), mode: .display))
                    index += 1; continue
                }
            }
            if index + 1 < lines.count, let table = parseTable(lines, at: index) {
                flush(); result.append(.table(table.value)); index = table.next; continue
            }
            prose.append(line); index += 1
        }
        flush()
        return result.filter { if case .prose(let value) = $0 { return !value.isEmpty }; return true }
    }

    private static func hasCodeIndent(_ line: String) -> Bool {
        var columns = 0
        for char in line {
            if char == " " { columns += 1 }
            else if char == "\t" { columns += 4 - columns % 4 }
            else { break }
            if columns >= 4 { return true }
        }
        return false
    }

    private static func removingCodeIndent(_ line: String) -> String {
        var columns = 0, cursor = line.startIndex
        while cursor < line.endIndex, columns < 4 {
            if line[cursor] == " " { columns += 1 }
            else if line[cursor] == "\t" { columns += 4 - columns % 4 }
            else { break }
            cursor = line.index(after: cursor)
        }
        return String(line[cursor...])
    }

    /// A partially consumed tab retains the remaining columns as spaces.
    private static func removingFenceIndent(_ line: String, columns: Int) -> String {
        var consumed = 0, cursor = line.startIndex
        while consumed < columns, cursor < line.endIndex {
            let character = line[cursor]
            guard character == " " || character == "\t" else { break }
            let next = character == " " ? consumed + 1 : consumed + 4 - consumed % 4
            cursor = line.index(after: cursor)
            if next > columns { return String(repeating: " ", count: next - columns) + line[cursor...] }
            consumed = next
        }
        return String(line[cursor...])
    }

    private func openingFence(_ line: String) -> (marker: String, language: String?, indentation: Int)? {
        let indentation = line.prefix { $0 == " " || $0 == "\t" }
        guard !indentation.contains("\t"), indentation.count <= 3 else { return nil }
        let trimmed = line.dropFirst(indentation.count)
        guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else { return nil }
        let char = trimmed.first!
        let marker = String(trimmed.prefix(while: { $0 == char }))
        guard marker.count >= 3 else { return nil }
        let tag = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        guard char != "`" || !tag.contains("`") else { return nil }
        return (marker, tag.isEmpty ? nil : String(tag.split(whereSeparator: \.isWhitespace).first!), indentation.count)
    }

    private func isClosingFence(_ line: String, marker: String) -> Bool {
        let indentation = line.prefix { $0 == " " || $0 == "\t" }
        guard !indentation.contains("\t"), indentation.count <= 3 else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.allSatisfy { $0 == marker.first } && trimmed.count >= marker.count
    }

    private func parseTable(_ lines: [String], at start: Int) -> (value: MarkdownTable, next: Int)? {
        guard start + 1 < lines.count else { return nil }
        // Code indentation, headings, lists and quotes cannot be reinterpreted
        // as a top-level table merely because their text contains pipes.
        // A leading '<' may instead be an inline autolink in a valid header.
        let indentation = lines[start].prefix { $0 == " " || $0 == "\t" }
        let header = lines[start].dropFirst(indentation.count)
        let separatorIndentation = lines[start + 1].prefix { $0 == " " || $0 == "\t" }
        guard !indentation.contains("\t"), indentation.count <= 3,
              (!startsOtherBlock(lines[start]) || header.hasPrefix("<")),
              !separatorIndentation.contains("\t"), separatorIndentation.count <= 3 else { return nil }
        // A delimiter row without a pipe is a setext heading, not a GFM table.
        guard containsUnescapedPipe(lines[start]) || containsUnescapedPipe(lines[start + 1]) else { return nil }
        let headers = cells(lines[start]), separator = cells(lines[start + 1])
        guard headers.count > 0, headers.count == separator.count,
              separator.allSatisfy({ cell in
                  var value = cell.trimmingCharacters(in: .whitespaces)[...]
                  if value.first == ":" { value.removeFirst() }
                  if value.last == ":" { value.removeLast() }
                  return !value.isEmpty && value.allSatisfy { $0 == "-" }
              }) else { return nil }
        var rows: [[String]] = [], cursor = start + 2
        // Missing cells can amplify small inputs dramatically. Once this budget
        // is exhausted, leave the remaining source as prose rather than discard it.
        var remainingPadding = 16_384
        while cursor < lines.count, !lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty,
              !startsOtherBlock(lines[cursor]) {
            var row = cells(lines[cursor])
            guard row.count <= headers.count else { break }
            let missing = headers.count - row.count
            guard missing <= remainingPadding else { break }
            remainingPadding -= missing
            row.append(contentsOf: repeatElement("", count: missing))
            rows.append(row); cursor += 1
        }
        let alignments: [MarkdownTable.Alignment] = separator.map { cell in
            let value = cell.trimmingCharacters(in: .whitespaces)
            if value.first == ":", value.last == ":" { return .center }
            if value.first == ":" { return .left }
            if value.last == ":" { return .right }
            return .unspecified
        }
        return (MarkdownTable(headers: headers, rows: rows, alignments: alignments), cursor)
    }

    // Conservatively end the table before likely block syntax, even if the
    // number of pipes happens to match the header. Escaped markers remain data.
    private func startsOtherBlock(_ line: String) -> Bool {
        let indentation = line.prefix { $0 == " " || $0 == "\t" }
        if indentation.contains("\t") || indentation.count >= 4 { return true }
        let text = line.dropFirst(indentation.count)
        guard let first = text.first else { return true }
        if first == ">" || first == "<" || text.hasPrefix("$$") || text.hasPrefix("\\[") || openingFence(line) != nil { return true }
        if ["-", "*", "_"].contains(first) {
            let marks = text.filter { !$0.isWhitespace }
            if marks.count >= 3 && marks.allSatisfy({ $0 == first }) { return true }
        }
        if first == "#" {
            let marks = text.prefix { $0 == "#" }
            let rest = text.dropFirst(marks.count)
            if marks.count <= 6 && (rest.isEmpty || rest.first?.isWhitespace == true) { return true }
        }
        if first == "[", startsReferenceDefinition(text) { return true }
        if ["-", "+", "*"].contains(first) {
            let after = text.dropFirst()
            if after.isEmpty || after.first?.isWhitespace == true { return true }
        }
        let digits = text.prefix { $0 >= "0" && $0 <= "9" }
        if !digits.isEmpty, digits.count <= 9 {
            let after = text.dropFirst(digits.count)
            if let marker = after.first, marker == "." || marker == ")" {
                let rest = after.dropFirst()
                if rest.isEmpty || rest.first?.isWhitespace == true { return true }
            }
        }
        return false
    }

    private func startsReferenceDefinition(_ text: Substring) -> Bool {
        var escaped = false, labelHasContent = false
        for index in text.indices.dropFirst() {
            let character = text[index]
            if escaped { escaped = false; labelHasContent = true; continue }
            if character == "\\" { escaped = true; continue }
            if character == "]" {
                let next = text.index(after: index)
                return labelHasContent && next < text.endIndex && text[next] == ":"
            }
            if character == "[" { return false }
            labelHasContent = true
        }
        return false
    }

    private func cells(_ line: String) -> [String] {
        var value = line.trimmingCharacters(in: .whitespaces)
        if value.first == "|" { value.removeFirst() }
        if value.last == "|", value.dropLast().reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2) {
            value.removeLast()
        }
        var cells: [String] = [], current = "", escaped = false
        for ch in value {
            if escaped {
                if ch != "|" { current.append("\\") }
                current.append(ch); escaped = false
            }
            else if ch == "\\" { escaped = true }
            else if ch == "|" { cells.append(current.trimmingCharacters(in: .whitespaces)); current = "" }
            else { current.append(ch) }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces)); return cells
    }

    private func containsUnescapedPipe(_ line: String) -> Bool {
        var escaped = false
        for character in line {
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true }
            else if character == "|" { return true }
        }
        return false
    }

    private func parseMath(in prose: String) -> [RichMarkdownBlock] {
        // Inline math must stay inside its paragraph, list item or heading.
        // Extract only display equations, never formula-looking inline code/URLs.
        var blocks: [RichMarkdownBlock] = [], cursor = prose.startIndex
        for span in MarkdownMathScanner.spans(in: prose, mode: .display) {
            if cursor < span.range.lowerBound { blocks.append(.prose(String(prose[cursor..<span.range.lowerBound]))) }
            blocks.append(.math(source: span.source, mode: .display))
            cursor = span.range.upperBound
        }
        if cursor < prose.endIndex { blocks.append(.prose(String(prose[cursor...]))) }
        return blocks
    }
}
