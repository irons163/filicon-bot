import Foundation

/// RFC 6570 URI-template expansion. Values remain data; this type does not open the resulting URI.
public struct MCPURITemplate: Sendable {
    public struct Pair: Hashable, Sendable {
        public let name: String
        public let value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }
    public enum Value: Hashable, Sendable {
        case string(String)
        case list([String])
        case map([Pair])
    }
    private struct Variable: Sendable {
        let name: String
        let prefix: Int?
        let explode: Bool
    }
    private enum Part: Sendable {
        case literal(String)
        case expression(UInt8?, [Variable])
    }
    private let parts: [Part]
    public let variableNames: [String]

    public init(_ template: String) throws {
        guard template.utf8.count <= 8_192 else { throw MCPError.outputLimitExceeded }
        let scalars = Array(template.unicodeScalars)
        var index = 0, literal = "", parts: [Part] = [], names: [String] = [], seen = Set<String>()
        func finishLiteral() { if !literal.isEmpty { parts.append(.literal(literal)); literal = "" } }
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "{" {
                finishLiteral(); index += 1
                let start = index
                while index < scalars.count && scalars[index] != "}" {
                    guard scalars[index] != "{" else { throw MCPError.malformedMessage("Nested URI template expression") }
                    index += 1
                }
                guard index < scalars.count else { throw MCPError.malformedMessage("Unclosed URI template expression") }
                let expression = String(String.UnicodeScalarView(scalars[start..<index]))
                let parsed = try Self.parseExpression(expression)
                for variable in parsed.1 where seen.insert(variable.name).inserted {
                    names.append(variable.name)
                    guard names.count <= 1_000 else { throw MCPError.outputLimitExceeded }
                }
                parts.append(.expression(parsed.0, parsed.1)); index += 1
            } else {
                guard scalar != "}", Self.validLiteralScalar(scalar) else { throw MCPError.malformedMessage("Invalid URI template literal") }
                if scalar == "%" {
                    guard index + 2 < scalars.count, Self.isHex(scalars[index + 1]), Self.isHex(scalars[index + 2]) else {
                        throw MCPError.malformedMessage("Invalid URI template percent encoding")
                    }
                    literal.unicodeScalars.append(scalar); literal.unicodeScalars.append(scalars[index + 1]); literal.unicodeScalars.append(scalars[index + 2]); index += 3
                } else {
                    literal.unicodeScalars.append(scalar); index += 1
                }
            }
        }
        finishLiteral(); self.parts = parts; variableNames = names
    }

    public func expand(_ values: [String: Value]) throws -> String {
        guard values.count <= 1_000 else { throw MCPError.outputLimitExceeded }
        var inputBytes = 0
        for (key, value) in values {
            inputBytes += key.utf8.count
            switch value {
            case .string(let value): inputBytes += value.utf8.count
            case .list(let items):
                guard items.count <= 1_000 else { throw MCPError.outputLimitExceeded }
                inputBytes += items.reduce(0) { $0 + $1.utf8.count }
            case .map(let pairs):
                guard pairs.count <= 1_000, Set(pairs.map(\.name)).count == pairs.count else { throw MCPError.malformedMessage("Invalid URI template map") }
                inputBytes += pairs.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count }
            }
            guard inputBytes <= 1_024 * 1_024 else { throw MCPError.outputLimitExceeded }
        }
        var output = ""
        for part in parts {
            let result: String
            switch part {
            case .literal(let text): result = Self.encode(text, allowReserved: true)
            case .expression(let op, let variables): result = try Self.expandExpression(op, variables: variables, values: values)
            }
            guard result.utf8.count <= 4 * 1_024 * 1_024 - output.utf8.count else { throw MCPError.outputLimitExceeded }
            output += result
        }
        return output
    }

    private static func parseExpression(_ expression: String) throws -> (UInt8?, [Variable]) {
        var bytes = Array(expression.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 < 128 }) else { throw MCPError.malformedMessage("Invalid URI template expression") }
        let allowed: [UInt8] = [43, 35, 46, 47, 59, 63, 38] // + # . / ; ? &
        let op: UInt8?
        if allowed.contains(bytes[0]) { op = bytes.removeFirst() } else { op = nil }
        guard !bytes.isEmpty else { throw MCPError.malformedMessage("Empty URI template expression") }
        let pieces = String(decoding: bytes, as: UTF8.self).split(separator: ",", omittingEmptySubsequences: false)
        let variables: [Variable] = try pieces.map { piece in
            let spec = String(piece)
            let split = spec.split(separator: ":", omittingEmptySubsequences: false)
            guard split.count <= 2 else { throw MCPError.malformedMessage("Invalid URI template modifier") }
            var name = String(split[0]); var explode = false; var prefix: Int?
            if name.hasSuffix("*") { explode = true; name.removeLast() }
            guard validVariableName(name), !(explode && split.count == 2) else { throw MCPError.malformedMessage("Invalid URI template variable") }
            if split.count == 2 {
                let digits = String(split[1])
                guard (1...4).contains(digits.utf8.count), digits.first != "0",
                      digits.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(digits) else {
                    throw MCPError.malformedMessage("Invalid URI template prefix")
                }
                prefix = length
            }
            return Variable(name: name, prefix: prefix, explode: explode)
        }
        return (op, variables)
    }

    private static func validVariableName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        var i = 0, needsCharacter = true
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 46 { if needsCharacter { return false }; needsCharacter = true; i += 1; continue }
            if byte == 37 {
                guard i + 2 < bytes.count, isHex(bytes[i + 1]), isHex(bytes[i + 2]) else { return false }
                i += 3; needsCharacter = false; continue
            }
            guard (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95 else { return false }
            needsCharacter = false; i += 1
        }
        return !needsCharacter
    }

    private static func validLiteralScalar(_ scalar: Unicode.Scalar) -> Bool {
        let code = scalar.value
        if code < 128 {
            return code == 37 || code == 33 || (35...36).contains(code) || (38...39).contains(code) ||
                (40...59).contains(code) || code == 61 || (63...91).contains(code) ||
                code == 93 || code == 95 || (97...122).contains(code) || code == 126
        }
        if (0x00A0...0xD7FF).contains(code) || (0xE000...0xFDCF).contains(code) || (0xFDF0...0xFFEF).contains(code) { return true }
        if (0x10000...0xDFFFD).contains(code) || (0xE1000...0xEFFFD).contains(code) || (0xF0000...0x10FFFD).contains(code) {
            return code & 0xFFFF <= 0xFFFD
        }
        return false
    }
    private static func isHex(_ scalar: Unicode.Scalar) -> Bool { scalar.value < 128 && isHex(UInt8(scalar.value)) }
    private static func isHex(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte) }
    private static func hexValue(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> UInt8 {
        func digit(_ c: Unicode.Scalar) -> UInt8 { let v = UInt8(c.value); return v <= 57 ? v - 48 : (v & ~32) - 55 }
        return digit(a) * 16 + digit(b)
    }

    /// Prefixes count Unicode scalars and do not split percent-encoded UTF-8 code points.
    private static func prefix(_ input: String, length: Int) -> String {
        let scalars = Array(input.unicodeScalars)
        var i = 0, count = 0, result = ""
        while i < scalars.count && count < length {
            var end = i + 1
            if scalars[i] == "%", i + 2 < scalars.count, isHex(scalars[i + 1]), isHex(scalars[i + 2]) {
                let first = hexValue(scalars[i + 1], scalars[i + 2])
                let needed = first >= 0xF0 && first <= 0xF4 ? 4 : first >= 0xE0 && first <= 0xEF ? 3 : first >= 0xC2 && first <= 0xDF ? 2 : 1
                var bytes = [first], cursor = i + 3
                while bytes.count < needed, cursor + 2 < scalars.count, scalars[cursor] == "%", isHex(scalars[cursor + 1]), isHex(scalars[cursor + 2]) {
                    bytes.append(hexValue(scalars[cursor + 1], scalars[cursor + 2])); cursor += 3
                }
                end = bytes.count == needed && String(bytes: bytes, encoding: .utf8) != nil ? cursor : i + 3
            }
            result.unicodeScalars.append(contentsOf: scalars[i..<end]); i = end; count += 1
        }
        return result
    }

    private static func encode(_ input: String, allowReserved: Bool) -> String {
        let bytes = Array(input.utf8), hex = Array("0123456789ABCDEF".utf8)
        let reserved = Set("!#$&'()*+,/:;=?@[]".utf8)
        var output = [UInt8](); output.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if allowReserved && b == 37 && i + 2 < bytes.count && isHex(bytes[i + 1]) && isHex(bytes[i + 2]) {
                output.append(contentsOf: bytes[i...i + 2]); i += 3; continue
            }
            if (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || [45, 46, 95, 126].contains(b) || (allowReserved && reserved.contains(b)) {
                output.append(b)
            } else { output.append(37); output.append(hex[Int(b >> 4)]); output.append(hex[Int(b & 15)]) }
            i += 1
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func expandExpression(_ op: UInt8?, variables: [Variable], values: [String: Value]) throws -> String {
        let first: String, separator: String, named: Bool, emptySuffix: String, allowReserved: Bool
        switch op {
        case 43: (first, separator, named, emptySuffix, allowReserved) = ("", ",", false, "", true)
        case 35: (first, separator, named, emptySuffix, allowReserved) = ("#", ",", false, "", true)
        case 46: (first, separator, named, emptySuffix, allowReserved) = (".", ".", false, "", false)
        case 47: (first, separator, named, emptySuffix, allowReserved) = ("/", "/", false, "", false)
        case 59: (first, separator, named, emptySuffix, allowReserved) = (";", ";", true, "", false)
        case 63: (first, separator, named, emptySuffix, allowReserved) = ("?", "&", true, "=", false)
        case 38: (first, separator, named, emptySuffix, allowReserved) = ("&", "&", true, "=", false)
        default: (first, separator, named, emptySuffix, allowReserved) = ("", ",", false, "", false)
        }
        var segments: [String] = [], segmentBytes = 0
        func addSegment(_ value: String) throws {
            let added = value.utf8.count + (segments.isEmpty ? first.utf8.count : separator.utf8.count)
            guard added <= 4 * 1_024 * 1_024 - segmentBytes else { throw MCPError.outputLimitExceeded }
            segmentBytes += added; segments.append(value)
        }
        func encodeValue(_ value: String) -> String { encode(value, allowReserved: allowReserved) }
        func namedValue(_ key: String, _ value: String) -> String { key + (value.isEmpty ? emptySuffix : "=" + value) }
        for variable in variables {
            guard let value = values[variable.name] else { continue }
            let name = variable.name // Percent-encoded triplets in variable names remain literal.
            switch value {
            case .string(let raw):
                let limited = variable.prefix.map { prefix(raw, length: $0) } ?? raw
                let encoded = encodeValue(limited)
                try addSegment(named ? namedValue(name, encoded) : encoded)
            case .list(let items):
                guard variable.prefix == nil else { throw MCPError.malformedMessage("Prefix modifier on URI template list") }
                guard !items.isEmpty else { continue }
                let encoded = items.map(encodeValue)
                if variable.explode {
                    for item in encoded { try addSegment(named ? namedValue(name, item) : item) }
                } else {
                    let joined = encoded.joined(separator: ",")
                    try addSegment(named ? namedValue(name, joined) : joined)
                }
            case .map(let pairs):
                guard variable.prefix == nil else { throw MCPError.malformedMessage("Prefix modifier on URI template map") }
                guard !pairs.isEmpty else { continue }
                if variable.explode {
                    for pair in pairs {
                        let key = encodeValue(pair.name), value = encodeValue(pair.value)
                        try addSegment(named ? namedValue(key, value) : key + "=" + value)
                    }
                } else {
                    let joined = pairs.flatMap { [encodeValue($0.name), encodeValue($0.value)] }.joined(separator: ",")
                    try addSegment(named ? namedValue(name, joined) : joined)
                }
            }
        }
        return segments.isEmpty ? "" : first + segments.joined(separator: separator)
    }
}
