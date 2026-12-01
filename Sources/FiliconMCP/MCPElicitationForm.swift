import Foundation

public enum MCPElicitationFormError: LocalizedError, Equatable, Sendable {
    case invalid(String)
    public var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
}

public struct MCPElicitationForm: Sendable, Equatable {
    public struct Choice: Sendable, Equatable {
        public let value: String
        public let title: String
    }
    public struct TextRules: Sendable, Equatable {
        public let min: Int?
        public let max: Int?
        public let pattern: String?
        public let format: String?
    }
    public enum Kind: Sendable, Equatable {
        case string(TextRules)
        case number(integer: Bool, min: Double?, max: Double?)
        case boolean
        case choice([Choice], multiple: Bool, min: Int?, max: Int?, text: TextRules)
    }
    public struct Field: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let title: String
        public let description: String?
        public let required: Bool
        public let kind: Kind
        public let defaultValue: MCPJSONValue?
    }

    public let message: String
    public let fields: [Field]
    public var defaults: [String: MCPJSONValue] {
        Dictionary(uniqueKeysWithValues: fields.compactMap { field in field.defaultValue.map { (field.name, $0) } })
    }

    public init(params: MCPJSONValue?) throws {
        guard let object = params?.objectValue,
              object["mode"] == nil || object["mode"] == .string("form"),
              let message = object["message"]?.stringValue, !message.isEmpty, message.utf8.count <= 8_192,
              let schema = object["requestedSchema"]?.objectValue, schema["type"] == .string("object"),
              let properties = schema["properties"]?.objectValue, properties.count <= 40 else {
            throw MCPElicitationFormError.invalid("Invalid form request.")
        }
        try Self.allowedKeys(schema, ["type", "properties", "required", "title", "description", "additionalProperties", "$schema"])
        if let value = schema["additionalProperties"], value.boolValue == nil { throw MCPElicitationFormError.invalid("Unsupported form properties.") }
        let required = try Self.strings(schema["required"], maximum: 40) ?? []
        guard Set(required).count == required.count, Set(required).isSubset(of: Set(properties.keys)) else {
            throw MCPElicitationFormError.invalid("Invalid required fields.")
        }
        self.message = message
        self.fields = try properties.keys.sorted().map { name in
            guard !name.isEmpty, name.utf8.count <= 256, let property = properties[name]?.objectValue,
                  let type = property["type"]?.stringValue else {
                throw MCPElicitationFormError.invalid("Invalid form field.")
            }
            let title = try Self.text(property["title"], fallback: name, maximum: 512) ?? name
            let description = try Self.text(property["description"], fallback: nil, maximum: 2_048)
            let kind: Kind
            switch type {
            case "string":
                try Self.allowedKeys(property, ["type", "title", "description", "default", "minLength", "maxLength", "pattern", "format", "enum", "enumNames", "oneOf"])
                let rules = try Self.textRules(property)
                if let choices = try Self.choices(property, multiple: false) {
                    kind = .choice(choices, multiple: false, min: nil, max: nil, text: rules)
                } else {
                    kind = .string(rules)
                }
            case "number", "integer":
                try Self.allowedKeys(property, ["type", "title", "description", "default", "minimum", "maximum"])
                let min = try Self.numeric(property["minimum"]), max = try Self.numeric(property["maximum"])
                if let min, let max, min > max { throw MCPElicitationFormError.invalid("Invalid number limits.") }
                kind = .number(integer: type == "integer", min: min, max: max)
            case "boolean":
                try Self.allowedKeys(property, ["type", "title", "description", "default"])
                kind = .boolean
            case "array":
                try Self.allowedKeys(property, ["type", "title", "description", "default", "minItems", "maxItems", "items"])
                guard let items = property["items"]?.objectValue,
                      let choices = try Self.choices(items, multiple: true) else { throw MCPElicitationFormError.invalid("Unsupported array field.") }
                try Self.allowedKeys(items, ["type", "enum", "enumNames", "anyOf", "minLength", "maxLength", "pattern", "format"])
                if let type = items["type"], type != .string("string") { throw MCPElicitationFormError.invalid("Invalid choice type.") }
                let min = try Self.nonnegativeInt(property["minItems"]), max = try Self.nonnegativeInt(property["maxItems"])
                if let min, let max, min > max { throw MCPElicitationFormError.invalid("Invalid selection limits.") }
                kind = .choice(choices, multiple: true, min: min, max: max, text: try Self.textRules(items))
            default: throw MCPElicitationFormError.invalid("Unsupported field type.")
            }
            let field = Field(name: name, title: title, description: description,
                              required: required.contains(name), kind: kind, defaultValue: property["default"])
            if let value = field.defaultValue { try Self.validate(value, for: field) }
            return field
        }
    }

    public func validate(_ values: [String: MCPJSONValue]) throws -> MCPJSONValue {
        guard Set(values.keys).isSubset(of: Set(fields.map(\.name))) else { throw MCPElicitationFormError.invalid("Unexpected form field.") }
        for field in fields {
            if let value = values[field.name] { try Self.validate(value, for: field) }
            else if field.required { throw MCPElicitationFormError.invalid("Required field: \(field.title)") }
        }
        return .object(values)
    }

    private static func validate(_ value: MCPJSONValue, for field: Field) throws {
        func invalid() -> MCPElicitationFormError { .invalid("Invalid value: \(field.title)") }
        switch field.kind {
        case .string(let rules):
            guard let text = value.stringValue, try validateText(text, rules: rules) else { throw invalid() }
        case let .number(integer, min, max):
            guard case .number(let number) = value, number.isFinite, abs(number) <= 9_007_199_254_740_991,
                  !integer || number.rounded(.towardZero) == number else { throw invalid() }
            if let min, number < min { throw invalid() }
            if let max, number > max { throw invalid() }
        case .boolean:
            guard value.boolValue != nil else { throw invalid() }
        case let .choice(choices, multiple, min, max, rules):
            let allowed = Set(choices.map(\.value))
            if multiple {
                guard let items = value.arrayValue, items.count <= 100 else { throw invalid() }
                let selected = items.compactMap(\.stringValue)
                guard selected.count == items.count, Set(selected).count == selected.count,
                      Set(selected).isSubset(of: allowed) else { throw invalid() }
                for value in selected { if try !validateText(value, rules: rules) { throw invalid() } }
                if let min, selected.count < min { throw invalid() }
                if let max, selected.count > max { throw invalid() }
            } else {
                guard let selected = value.stringValue, allowed.contains(selected), try validateText(selected, rules: rules) else { throw invalid() }
            }
        }
    }

    private static func textRules(_ object: [String: MCPJSONValue]) throws -> TextRules {
        let min = try nonnegativeInt(object["minLength"]), max = try nonnegativeInt(object["maxLength"])
        if let min, let max, min > max { throw MCPElicitationFormError.invalid("Invalid string limits.") }
        let pattern = try text(object["pattern"], fallback: nil, maximum: 512)
        if let pattern, (try? NSRegularExpression(pattern: pattern)) == nil { throw MCPElicitationFormError.invalid("Invalid pattern.") }
        let format = try text(object["format"], fallback: nil, maximum: 40)
        if let format, !["email", "uri", "date", "date-time"].contains(format) { throw MCPElicitationFormError.invalid("Unsupported string format.") }
        return .init(min: min, max: max, pattern: pattern, format: format)
    }

    private static func validateText(_ text: String, rules: TextRules) throws -> Bool {
        guard text.utf8.count <= 16_384 else { return false }
        let length = text.unicodeScalars.count
        if let min = rules.min, length < min { return false }
        if let max = rules.max, length > max { return false }
        if let pattern = rules.pattern, try !matches(pattern, text: text) { return false }
        if let format = rules.format, !validFormat(format, text: text) { return false }
        return true
    }

    private static func matches(_ pattern: String, text: String) throws -> Bool {
        let expression = try NSRegularExpression(pattern: pattern)
        let limit = DispatchTime.now().uptimeNanoseconds + 50_000_000
        var matched = false, expired = false
        expression.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(text.startIndex..., in: text)) { result, _, stop in
            if DispatchTime.now().uptimeNanoseconds >= limit { expired = true; stop.pointee = true }
            else if result != nil { matched = true; stop.pointee = true }
        }
        if expired { throw MCPElicitationFormError.invalid("Form pattern validation timed out.") }
        return matched
    }

    private static func validFormat(_ format: String, text: String) -> Bool {
        switch format {
        case "email":
            let parts = text.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } && !text.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
        case "uri": return URLComponents(string: text)?.scheme?.isEmpty == false
        case "date":
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withFullDate]
            return formatter.date(from: text).map { formatter.string(from: $0) == text } ?? false
        case "date-time":
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime]
            if formatter.date(from: text) != nil { return true }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) != nil
        default: return false
        }
    }

    private static func choices(_ object: [String: MCPJSONValue], multiple: Bool) throws -> [Choice]? {
        let alternatives = multiple ? object["anyOf"] : object["oneOf"]
        if let alternatives {
            guard object["enum"] == nil, object["enumNames"] == nil else { throw MCPElicitationFormError.invalid("Ambiguous choices.") }
            guard let items = alternatives.arrayValue, !items.isEmpty, items.count <= 100 else { throw MCPElicitationFormError.invalid("Invalid choices.") }
            let values = try items.map { item -> Choice in
                guard let pair = item.objectValue, let value = pair["const"]?.stringValue,
                      value.utf8.count <= 2_048 else { throw MCPElicitationFormError.invalid("Invalid choice.") }
                try allowedKeys(pair, ["const", "title"])
                return .init(value: value, title: try text(pair["title"], fallback: value, maximum: 512) ?? value)
            }
            guard Set(values.map(\.value)).count == values.count else { throw MCPElicitationFormError.invalid("Duplicate choices.") }
            return values
        }
        guard let values = try strings(object["enum"], maximum: 100) else {
            if object["enumNames"] != nil { throw MCPElicitationFormError.invalid("Choice titles require choices.") }
            return nil
        }
        guard !values.isEmpty, Set(values).count == values.count else { throw MCPElicitationFormError.invalid("Invalid choices.") }
        let titles = try strings(object["enumNames"], maximum: 100)
        if let titles, titles.count != values.count { throw MCPElicitationFormError.invalid("Invalid choice titles.") }
        return values.enumerated().map { .init(value: $0.element, title: titles?[$0.offset] ?? $0.element) }
    }

    private static func allowedKeys(_ object: [String: MCPJSONValue], _ allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else { throw MCPElicitationFormError.invalid("Unsupported form constraint.") }
    }

    private static func text(_ value: MCPJSONValue?, fallback: String?, maximum: Int) throws -> String? {
        guard let value else { return fallback }
        guard let text = value.stringValue, text.utf8.count <= maximum else { throw MCPElicitationFormError.invalid("Invalid form text.") }
        return text
    }
    private static func strings(_ value: MCPJSONValue?, maximum: Int) throws -> [String]? {
        guard let value else { return nil }
        guard let values = value.arrayValue, values.count <= maximum else { throw MCPElicitationFormError.invalid("Invalid form list.") }
        return try values.map { value in
            guard let text = value.stringValue, text.utf8.count <= 2_048 else { throw MCPElicitationFormError.invalid("Invalid form list item.") }
            return text
        }
    }
    private static func numeric(_ value: MCPJSONValue?) throws -> Double? {
        guard let value else { return nil }
        guard case .number(let number) = value, number.isFinite, abs(number) <= 9_007_199_254_740_991 else { throw MCPElicitationFormError.invalid("Invalid numeric limit.") }
        return number
    }
    private static func nonnegativeInt(_ value: MCPJSONValue?) throws -> Int? {
        guard let number = try numeric(value) else { return nil }
        guard number >= 0, number <= 16_384, number.rounded(.towardZero) == number else { throw MCPElicitationFormError.invalid("Invalid form limit.") }
        return Int(number)
    }
}
