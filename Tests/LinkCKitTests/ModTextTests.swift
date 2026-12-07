import XCTest
@testable import LinkCKit

/// Text a mod controls, made safe to put in a one-line strip, an alert or a log.
final class ModTextTests: XCTestCase {
    func testALineStaysAsItIs() {
        XCTAssertEqual(ModText.line("two sessions are waiting", limit: 80), "two sessions are waiting")
    }

    func testNewlinesTabsAndControlCharactersBecomeOneSpace() {
        XCTAssertEqual(ModText.line("a\nb\r\n\tc\u{1b}[31md\u{7}", limit: 80), "a b c [31md")
        XCTAssertEqual(ModText.line("  padded   out  ", limit: 80), "padded out")
    }

    func testALongLineIsCutWithAnEllipsisAtTheLimit() {
        let cut = ModText.line(String(repeating: "x", count: 500), limit: 10)
        XCTAssertEqual(cut, "xxxxxxxxx…")
        XCTAssertEqual(cut.count, 10)
        XCTAssertEqual(ModText.line("exactly ten", limit: 11), "exactly ten", "a line at the limit is not cut")
    }

    func testCharactersAreCountedNotBytes() {
        XCTAssertEqual(ModText.line("日本語日本語", limit: 4), "日本語…")
    }

    func testInvisibleFormattingCharactersAreRemoved() {
        // Bidi overrides and isolates, zero-width characters and the byte-order mark change how a line reads
        // without showing: "mod x: ok\u{202E}" can make text after it run backwards.
        let sneaky = "safe\u{202E}txet\u{2066}in\u{2069}\u{200B}vis\u{200D}ible\u{FEFF}"
        XCTAssertEqual(ModText.line(sneaky, limit: 80), "safetxetinvisible")
        XCTAssertEqual(ModText.line("a \u{202E} b", limit: 80), "a b", "and the spaces around one do not pile up")
    }

    func testTheLimitCountsWhatIsLeft() {
        XCTAssertEqual(ModText.line(String(repeating: "\u{200B}x", count: 30), limit: 10), "xxxxxxxxx…")
    }
}
