import XCTest
@testable import LinkCKit

/// The composer read through a real terminal, fed the bytes the agent CLI writes for it: its example drawn dim,
/// a draft and a pasted chip drawn plain, the caret being the terminal's own cursor.
@MainActor
final class RemoteControlComposerTests: XCTestCase {
    private let dim = "\u{1b}[2m", undim = "\u{1b}[22m", inverse = "\u{1b}[7m", uninverse = "\u{1b}[27m"

    /// A screen with a prompt box whose first row holds `content`, as the CLI wrote it, read the way the sweep
    /// reads it: the rows, and the same rows with what is drawn dim left out.
    private func input(drawing content: String) -> RemoteControlScreen.Input {
        let session = TerminalSession(id: "test-composer-\(UUID().uuidString)", cwd: "/tmp", title: "composer")
        let rule = String(repeating: "─", count: 58)
        session.terminalView.feed(text: "⏺ Done.\r\n\r\n╭\(rule)╮\r\n│ ❯ \(content)\u{1b}[60G│\r\n╰\(rule)╯\r\n  ? for shortcuts")
        return RemoteControlScreen.input(in: session.screenSnapshot().rows, plainRows: session.plainRows)
    }

    func testTheDimExampleOfAnEmptyBoxReadsAsEmpty() {
        XCTAssertEqual(input(drawing: "\(dim)Try \"fix typecheck errors\"\(undim)"), .empty)
    }

    func testAPlainLetterWithTheCursorAfterItIsADraft() {
        XCTAssertEqual(input(drawing: "a\u{1b}[?25h"), .text)
    }

    func testAPastedChipIsADraft() {
        XCTAssertEqual(input(drawing: "[Pasted text #1 +29 lines]\u{1b}[?25h"), .text)
    }

    func testTypedWordsAreADraft() {
        XCTAssertEqual(input(drawing: "hello"), .text)
    }

    /// Anything drawn inverse is text, never the caret: the CLI draws its caret with the terminal's cursor.
    func testALetterDrawnInverseIsStillADraft() {
        XCTAssertEqual(input(drawing: "\(inverse)a\(uninverse)"), .text)
        XCTAssertEqual(input(drawing: "\(inverse)[Pasted text #1 +29 lines]\(uninverse)"), .text)
    }

    /// A dim example in wide characters leaves a cell after each, which must not read as text.
    func testADimExampleInWideCharactersReadsAsEmpty() {
        XCTAssertEqual(input(drawing: "\(dim)修复类型错误\(undim)"), .empty)
        XCTAssertEqual(input(drawing: "\(dim)🙂 fix it\(undim)"), .empty)
    }

    /// SwiftTerm keeps a character outside the basic plane, or one made of several scalars, as an index into a table
    /// and not as the character: a draft of only those is a draft all the same.
    func testADraftOfOnlyEmojiOrClustersIsADraft() {
        let drafts = ["🙂", "👍", "👍🏽", "🇺🇸", "❤\u{fe0f}", "e\u{301}", "𠀀"]
        for draft in drafts {
            XCTAssertEqual(input(drawing: draft), .text, "\(draft.unicodeScalars.map { String($0.value, radix: 16) })")
        }
    }

    func testADimExampleOutsideTheBasicPlaneReadsAsEmpty() {
        XCTAssertEqual(input(drawing: "\(dim)𠀀𠀁\(undim)"), .empty)
        XCTAssertEqual(input(drawing: "\(dim)👍🏽 🇺🇸\(undim)"), .empty)
    }

    func testWideCharactersTypedAreADraft() {
        XCTAssertEqual(input(drawing: "修复"), .text)
    }
}
