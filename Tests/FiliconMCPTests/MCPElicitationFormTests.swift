import Foundation
import XCTest
@testable import FiliconMCP

final class MCPElicitationFormTests: XCTestCase {
    private func form(_ json: String) throws -> MCPElicitationForm {
        try MCPElicitationForm(params: JSONDecoder().decode(MCPJSONValue.self, from: Data(json.utf8)))
    }

    func testStructuredFormDefaultsRequiredFieldsAndConstraints() throws {
        let form = try form(#"{"message":"Review","requestedSchema":{"type":"object","properties":{"name":{"type":"string","minLength":2,"maxLength":5,"pattern":"^[A-Z]+$"},"age":{"type":"integer","minimum":18,"maximum":99},"ok":{"type":"boolean","default":false},"color":{"type":"string","oneOf":[{"const":"red","title":"Red"},{"const":"blue","title":"Blue"}]},"tags":{"type":"array","minItems":1,"maxItems":2,"items":{"type":"string","enum":["one","two"]}}},"required":["name","age","ok","color","tags"]}}"#)
        XCTAssertEqual(form.defaults, ["ok": .bool(false)])
        let values: [String: MCPJSONValue] = ["name": .string("AB"), "age": .number(20), "ok": .bool(false),
            "color": .string("red"), "tags": .array([.string("one")])]
        XCTAssertEqual(try form.validate(values), .object(values))
        var invalid = values; invalid["name"] = .string("bad")
        XCTAssertThrowsError(try form.validate(invalid))
        invalid = values; invalid["age"] = .number(20.5)
        XCTAssertThrowsError(try form.validate(invalid))
        invalid = values; invalid["tags"] = .array([.string("one"), .string("one")])
        XCTAssertThrowsError(try form.validate(invalid))
        invalid = values; invalid.removeValue(forKey: "ok")
        XCTAssertThrowsError(try form.validate(invalid))
        invalid = values; invalid["other"] = .string("extra")
        XCTAssertThrowsError(try form.validate(invalid))
    }

    func testFormatsAndMultiselectTitledValues() throws {
        let form = try form(#"{"mode":"form","message":"Details","requestedSchema":{"type":"object","properties":{"email":{"type":"string","format":"email"},"when":{"type":"string","format":"date-time"},"selection":{"type":"array","items":{"anyOf":[{"const":"a","title":"Alpha"},{"const":"b","title":"Beta"}]}}}}}"#)
        XCTAssertNoThrow(try form.validate(["email": .string("person@example.test"), "when": .string("2026-11-07T12:30:00Z"), "selection": .array([.string("a")])]))
        XCTAssertThrowsError(try form.validate(["email": .string("not-an-email")]))
        XCTAssertThrowsError(try form.validate(["when": .string("tomorrow")]))
        XCTAssertThrowsError(try form.validate(["selection": .array([.string("c")])]))
    }

    func testChoiceStringConstraintsAreNotIgnored() throws {
        let form = try form(#"{"message":"Pick","requestedSchema":{"type":"object","properties":{"choice":{"type":"string","enum":["a","ab"],"minLength":2}}}}"#)
        XCTAssertThrowsError(try form.validate(["choice": .string("a")]))
        XCTAssertNoThrow(try form.validate(["choice": .string("ab")]))
    }

    func testRejectsUnsupportedConstraintsInvalidDefaultsAndMode() throws {
        for json in [
            #"{"mode":"url","message":"x","requestedSchema":{"type":"object","properties":{}}}"#,
            #"{"message":"x","requestedSchema":{"type":"object","properties":{"x":{"type":"string","not":{"const":"secret"}}}}}"#,
            #"{"message":"x","requestedSchema":{"type":"object","properties":{"x":{"type":"integer","default":1.5}}}}"#,
            #"{"message":"x","requestedSchema":{"type":"object","properties":{"x":{"type":"string","pattern":"["}}}}"#,
            #"{"message":"x","requestedSchema":{"type":"object","properties":{},"required":["missing"]}}"#
        ] { XCTAssertThrowsError(try form(json)) }
    }

    func testUntrustedExpensivePatternDoesNotBlockIndefinitely() throws {
        let form = try form(#"{"message":"x","requestedSchema":{"type":"object","properties":{"x":{"type":"string","pattern":"^(a+)+$"}}}}"#)
        let start = Date()
        XCTAssertThrowsError(try form.validate(["x": .string(String(repeating: "a", count: 100) + "!")]))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
