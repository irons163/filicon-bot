import CoreFoundation
import Foundation
import FiliconDomain

/// Compare persisted messages with the exact values the user saw. Dates can
/// round-trip through SQLite/JSON with sub-microsecond floating-point drift.
enum ConversationMessageSnapshot {
    private static let dateKey = "$filicon-snapshot-date"

    static func matches(_ lhs: ChatMessage, _ rhs: ChatMessage) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.container(keyedBy: DateKey.self)
            try container.encode(date.timeIntervalSinceReferenceDate, forKey: .value)
        }
        let a = try JSONSerialization.jsonObject(with: encoder.encode(lhs), options: [.fragmentsAllowed])
        let b = try JSONSerialization.jsonObject(with: encoder.encode(rhs), options: [.fragmentsAllowed])
        return equal(a, b)
    }

    private enum DateKey: String, CodingKey { case value = "$filicon-snapshot-date" }

    private static func equal(_ lhs: Any, _ rhs: Any) -> Bool {
        if let a = lhs as? [String: Any], let b = rhs as? [String: Any] {
            guard a.count == b.count else { return false }
            if a.count == 1, let x = a[dateKey] as? NSNumber, let y = b[dateKey] as? NSNumber {
                return abs(x.doubleValue - y.doubleValue) < 0.000_01
            }
            return a.allSatisfy { key, value in b[key].map { equal(value, $0) } ?? false }
        }
        if let a = lhs as? [Any], let b = rhs as? [Any] {
            return a.count == b.count && zip(a, b).allSatisfy { equal($0, $1) }
        }
        if let a = lhs as? NSNumber, let b = rhs as? NSNumber {
            guard (CFGetTypeID(a) == CFBooleanGetTypeID()) == (CFGetTypeID(b) == CFBooleanGetTypeID()) else { return false }
            return a == b
        }
        if let a = lhs as? String, let b = rhs as? String { return a == b }
        return lhs is NSNull && rhs is NSNull
    }
}
