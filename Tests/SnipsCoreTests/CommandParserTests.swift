import XCTest
@testable import SnipsCore

final class CommandParserTests: XCTestCase {
    private let snippets = ["fn": "Jane"]

    private func parse(_ line: String) -> CommandParser.Result {
        CommandParser.parse(line, snippets: snippets)
    }

    func testAdd() {
        XCTAssertEqual(parse("/add phone +1 555 0100"), .add(name: "phone", text: "+1 555 0100", length: 22))
        XCTAssertEqual(parse("  /Add /LinkedIn   https://x.com/a  "), .add(name: "linkedin", text: "https://x.com/a", length: 34))
        XCTAssertEqual(parse("\t/add a\tb"), .add(name: "a", text: "b", length: 8))
    }

    func testRemove() {
        XCTAssertEqual(parse("/remove fn"), .remove(name: "fn", length: 10))
        XCTAssertEqual(parse("/REMOVE /FN "), .remove(name: "fn", length: 12))
    }

    func testInvalid() {
        for line in ["/add", "/add ", "/add fn", "/add fn    ", "/add bad.name x", "/add remove x", "/remove", "/remove nope"] {
            guard case .invalid = parse(line) else { return XCTFail("\(line.debugDescription) should be invalid") }
        }
    }

    func testNotACommand() {
        for line in ["", "hello", "hello /add x y", "x/add a b", "/addr x", "/adds x y", "/fn", "/remove @bob", "/remove a b", "add x y"] {
            XCTAssertEqual(parse(line), .notACommand, line)
        }
    }

    func testLengthCountsCharactersNotUTF16() {
        XCTAssertEqual(parse("/add hi 👋🏽 é"), .add(name: "hi", text: "👋🏽 é", length: 11))
    }
}
