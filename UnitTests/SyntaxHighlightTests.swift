import XCTest

/// The parts of a text file (Termoak/Model/SyntaxHighlight.swift).
final class SyntaxHighlightTests: XCTestCase {
    private typealias T = SyntaxHighlight.Token

    func testTokens() {
        let json = SyntaxHighlight.tokens(#""port"  : 8080, "ok": true"#, .json)
        XCTAssertTrue(json.contains(T(text: #""port""#, kind: .key)))
        XCTAssertTrue(json.contains(T(text: "8080", kind: .number)))
        XCTAssertTrue(json.contains(T(text: "true", kind: .keyword)))
        XCTAssertEqual(SyntaxHighlight.tokens("  # note", .settings), [T(text: "  # note", kind: .comment)])
        XCTAssertEqual(SyntaxHighlight.tokens("[unit]", .settings), [T(text: "[unit]", kind: .keyword)])
        XCTAssertEqual(SyntaxHighlight.tokens("a =", .settings), [T(text: "a =", kind: .key)])
        XCTAssertEqual(SyntaxHighlight.tokens("echo a#b", .shell).map(\.kind), [.plain])
    }

    func testNothingIsLost() {
        for line in ["a = \"b", "x // y", #"'it\'s' 12.5ms fn_1"#, "\"", "\\", "ñandú: \"é\"", "", "a=b:c # d"] {
            for lang in SyntaxHighlight.Lang.allCases {
                XCTAssertEqual(SyntaxHighlight.tokens(line, lang).map(\.text).joined(), line)
            }
        }
    }

    func testLanguagesAndLimits() {
        XCTAssertEqual(SyntaxHighlight.language("nginx.conf"), .shell)
        XCTAssertEqual(SyntaxHighlight.language("Dockerfile"), .shell)
        XCTAssertEqual(SyntaxHighlight.language("README"), .plain)
        XCTAssertTrue(SyntaxHighlight.colours("a", filename: "a.json"))
        XCTAssertFalse(SyntaxHighlight.colours(String(repeating: "a", count: SyntaxHighlight.maxBytes + 1), filename: "a.json"))
        let line = "{" + String(repeating: "\"a\":1,", count: 2_000) + "}"
        XCTAssertEqual(SyntaxHighlight.tokens(line, .json).count, 1)
    }
}
