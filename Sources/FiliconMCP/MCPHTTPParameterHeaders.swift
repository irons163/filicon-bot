import Foundation

/// Validated header projections for one immutable tools/list descriptor.
struct MCPHTTPParameterHeaders: Sendable {
    private struct Entry: Sendable {
        let path: [String]
        let name: String
        let type: String
    }
    private let entries: [Entry]

    init(schema: MCPJSONValue) throws {
        var found: [Entry] = [], names = Set<String>(), nodes = 0
        let dataKeywords: Set<String> = ["default", "const", "enum", "examples", "example", "description", "title", "$comment"]
        func visit(_ value: MCPJSONValue, path: [String], reachable: Bool, depth: Int) throws {
            nodes += 1
            guard nodes <= 50_000, depth <= 100 else { throw MCPError.outputLimitExceeded }
            switch value {
            case .array(let array):
                for child in array { try visit(child, path: path, reachable: false, depth: depth + 1) }
            case .object(let object):
                if let annotation = object["x-mcp-header"] {
                    guard reachable, !path.isEmpty, let name = annotation.stringValue, !name.isEmpty,
                          name.utf8.allSatisfy({ byte in
                              (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) || "!#$%&'*+-.^_`|~".utf8.contains(byte)
                          }), let type = object["type"]?.stringValue, ["string", "boolean", "integer"].contains(type),
                          names.insert(name.lowercased()).inserted else {
                        throw MCPError.malformedMessage("Invalid MCP parameter header annotation")
                    }
                    found.append(.init(path: path, name: name, type: type))
                }
                for (key, child) in object where key != "x-mcp-header" && !dataKeywords.contains(key) {
                    if key == "properties", let properties = child.objectValue {
                        for (name, property) in properties { try visit(property, path: path + [name], reachable: reachable, depth: depth + 1) }
                    } else { try visit(child, path: path, reachable: false, depth: depth + 1) }
                }
            default: break
            }
        }
        try visit(schema, path: [], reachable: true, depth: 0)
        entries = found
    }

    func extract(from arguments: MCPJSONValue) throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            var current: MCPJSONValue? = arguments
            for key in entry.path { current = current?.objectValue?[key] }
            guard let value = current, value != .null else { continue }
            let raw: String
            switch (entry.type, value) {
            case ("string", .string(let text)): raw = text
            case ("boolean", .bool(let flag)): raw = flag ? "true" : "false"
            case ("integer", .number(let number)):
                guard number.isFinite, number.rounded(.towardZero) == number, abs(number) <= 9_007_199_254_740_991 else {
                    throw MCPError.invalidConfiguration("MCP parameter header integer is out of range.")
                }
                raw = String(Int64(number))
            default: throw MCPError.invalidConfiguration("MCP parameter header value does not match its schema.")
            }
            result["Mcp-Param-\(entry.name)"] = raw
        }
        return result
    }
}
