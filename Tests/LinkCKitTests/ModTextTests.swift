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
}
