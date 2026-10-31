import Foundation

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

public struct RichMarkdownParser: Sendable {
    public init() {}

    public func parse(_ markdown: String) -> [RichMarkdownBlock] {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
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
            if let fence = openingFence(line) {
                flush()
                var body: [String] = []
                var cursor = index + 1
                while cursor < lines.count, !isClosingFence(lines[cursor], marker: fence.marker) {
                    body.append(lines[cursor]); cursor += 1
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

    private func openingFence(_ line: String) -> (marker: String, language: String?)? {
        let indentation = line.prefix { $0 == " " || $0 == "\t" }
        guard !indentation.contains("\t"), indentation.count <= 3 else { return nil }
        let trimmed = line.dropFirst(indentation.count)
        guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else { return nil }
        let char = trimmed.first!
        let marker = String(trimmed.prefix(while: { $0 == char }))
        guard marker.count >= 3 else { return nil }
        let tag = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        guard char != "`" || !tag.contains("`") else { return nil }
        return (marker, tag.isEmpty ? nil : String(tag.split(whereSeparator: \.isWhitespace).first!))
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
