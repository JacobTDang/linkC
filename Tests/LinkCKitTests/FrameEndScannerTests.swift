import XCTest
@testable import LinkCKit

final class FrameEndScannerTests: XCTestCase {
    private let end = "\u{1b}[?2026l"

    private func ends(_ chunks: String...) -> [[Int]] {
        var scanner = FrameEndScanner()
        return chunks.map { scanner.ends(in: Array($0.utf8)[...]) }
    }

    func testFindsTheLastByteOfEveryEndToggle() {
        XCTAssertEqual(ends("\(end)ab\(end)"), [[7, 17]])
        XCTAssertEqual(ends("text", "\u{1b}[?2026h", ""), [[], [], []])
    }

    func testFindsAToggleCutAnywhere() {
        for cut in 1..<end.count {
            XCTAssertEqual(ends("x" + end.prefix(cut), end.dropFirst(cut) + "y"), [[], [end.count - cut - 1]], "cut at \(cut)")
        }
    }

    func testAnUnfinishedToggleFollowedByAWholeOneIsNotMissed() {
        XCTAssertEqual(ends("\u{1b}[?20\(end)"), [[12]])
        XCTAssertEqual(ends("\u{1b}\(end)"), [[8]])
        XCTAssertEqual(ends("\u{1b}[?2026", "h\(end)"), [[], [8]])
    }

    func testIndexesAreTheSlicesOwn() {
        var scanner = FrameEndScanner()
        let bytes = Array("abc\(end)".utf8)
        XCTAssertEqual(scanner.ends(in: bytes[2...]), [bytes.count - 1])
    }
}
