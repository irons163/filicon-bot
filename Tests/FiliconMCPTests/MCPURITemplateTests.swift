import Foundation
import CoreFoundation
import XCTest
@testable import FiliconMCP

final class MCPURITemplateTests: XCTestCase {
    func testRFCExamplesAcrossAllOperatorsAndCompositeValues() throws {
        let values: [String: MCPURITemplate.Value] = [
            "var": .string("value"), "hello": .string("Hello World!"), "path": .string("/foo/bar"),
            "x": .string("1024"), "y": .string("768"), "empty": .string(""),
            "list": .list(["red", "green", "blue"]),
            "keys": .map([.init(name: "semi", value: ";"), .init(name: "dot", value: "."), .init(name: "comma", value: ",")])
        ]
        let examples: [(String, String)] = [
            ("{var}", "value"), ("'{var}'", "'value'"), ("{hello}", "Hello%20World%21"), ("{+hello}", "Hello%20World!"),
            ("{+path}/here", "/foo/bar/here"), ("{#path,x}", "#/foo/bar,1024"),
            ("X{.var,empty}", "X.value."), ("{/var,empty}", "/value/"),
            ("{;x,y,empty}", ";x=1024;y=768;empty"), ("{?x,y,empty}", "?x=1024&y=768&empty="),
            ("?fixed=yes{&x}", "?fixed=yes&x=1024"), ("{var:3}", "val"),
            ("{list}", "red,green,blue"), ("{/list*}", "/red/green/blue"),
            ("{;list*}", ";list=red;list=green;list=blue"), ("{?list*}", "?list=red&list=green&list=blue"),
            ("{keys}", "semi,%3B,dot,.,comma,%2C"), ("{keys*}", "semi=%3B,dot=.,comma=%2C"),
            ("{.keys*}", ".semi=%3B.dot=..comma=%2C"), ("{/keys*}", "/semi=%3B/dot=./comma=%2C"),
            ("{;keys*}", ";semi=%3B;dot=.;comma=%2C"), ("{?keys*}", "?semi=%3B&dot=.&comma=%2C"),
            ("{+keys*}", "semi=;,dot=.,comma=,"), ("{missing}{?missing}", "")
        ]
        for (template, expected) in examples {
            XCTAssertEqual(try MCPURITemplate(template).expand(values), expected, template)
        }
    }

    func testVariableNamesPercentEncodingAndUnicodePrefix() throws {
        let template = try MCPURITemplate("fixture://文/{a.b}/{a%2Eb}/{word:2}/{+escaped:1}")
        XCTAssertEqual(template.variableNames, ["a.b", "a%2Eb", "word", "escaped"])
        XCTAssertEqual(try template.expand(["a.b": .string("/"), "a%2Eb": .string("?"),
            "word": .string("e\u{301}x"), "escaped": .string("%E4%B8%ADz")]),
            "fixture://%E6%96%87/%2F/%3F/e%CC%81/%E4%B8%AD")
        XCTAssertEqual(try MCPURITemplate("{value}~{+value}").expand(["value": .string("a%2Fb /c")]), "a%252Fb%20%2Fc~a%2Fb%20/c")
    }

    func testUndefinedEmptyAndCompositeRules() throws {
        let template = try MCPURITemplate("{/undef,empty,none}{?none,empty,list*,keys*}")
        let values: [String: MCPURITemplate.Value] = ["empty": .string(""), "none": .list([]),
            "list": .list(["", "b"]), "keys": .map([.init(name: "a", value: ""), .init(name: "b", value: "2")])]
        XCTAssertEqual(try template.expand(values), "/?empty=&list=&list=b&a=&b=2")
        XCTAssertThrowsError(try MCPURITemplate("{list:2}").expand(["list": .list(["one"])]))
    }

    func testMalformedTemplatesAndBoundsAreRejected() throws {
        for source in ["{}", "{x", "x}", "{x,,y}", "{.}", "{x:0}", "{x:01}", "{x:10000}", "{x*,:2}", "{a..b}", "{a%2X}", "{!x}", "literal space/{x}", "{x{y}}"] {
            XCTAssertThrowsError(try MCPURITemplate(source), source)
        }
        for code: UInt32 in [0xFDD0, 0xE0001] {
            if let scalar = Unicode.Scalar(code) { XCTAssertThrowsError(try MCPURITemplate("fixture://x/" + String(scalar))) }
        }
        XCTAssertThrowsError(try MCPURITemplate(String(repeating: "a", count: 8_193)))
        let repeated = try MCPURITemplate(String(repeating: "{x}", count: 100))
        XCTAssertThrowsError(try repeated.expand(["x": .string(String(repeating: "x", count: 50_000))]))
    }
    func testRFCConformanceCorpus() throws {
        let files = ["spec-examples", "spec-examples-by-section", "extended-tests", "negative-tests"]
        var tested = 0
        for file in files {
            let url = try XCTUnwrap(Bundle.module.url(forResource: file, withExtension: "json", subdirectory: "URITemplate"))
            let data = try Data(contentsOf: url)
            let groups = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for groupName in groups.keys.sorted() {
                let group = try XCTUnwrap(groups[groupName] as? [String: Any])
                let source = try XCTUnwrap(group["variables"] as? [String: Any])
                var values: [String: MCPURITemplate.Value] = [:]
                for (key, value) in source { values[key] = Self.corpusValue(value) }
                let cases = try XCTUnwrap(group["testcases"] as? [[Any]])
                for entry in cases {
                    let template = try XCTUnwrap(entry.first as? String)
                    let expected = entry[1]
                    let expectsError = (expected as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && !$0.boolValue } ?? false
                    do {
                        let actual = try MCPURITemplate(template).expand(values)
                        let accepted = (expected as? String).map { [$0] } ?? (expected as? [String] ?? [])
                        XCTAssertFalse(expectsError, "\(file): \(groupName): \(template)")
                        if !expectsError { XCTAssertTrue(accepted.contains(actual), "\(file): \(groupName): \(template) -> \(actual)") }
                    } catch {
                        if !expectsError { XCTFail("\(file): \(groupName): \(template): \(error)") }
                    }
                    tested += 1
                }
            }
        }
        XCTAssertEqual(tested, 270)
    }

    private static func corpusString(_ value: Any) -> String? {
        if value is NSNull { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        return nil
    }
    private static func corpusValue(_ value: Any) -> MCPURITemplate.Value? {
        if let text = corpusString(value) { return .string(text) }
        if let list = value as? [Any] { return .list(list.compactMap(corpusString)) }
        if let object = value as? [String: Any] {
            return .map(object.keys.sorted().compactMap { key in corpusString(object[key]!).map { .init(name: key, value: $0) } })
        }
        return nil
    }

}
