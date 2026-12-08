import XCTest
@testable import LinkCKit

/// The REPL's line editor, fed the bytes a terminal sends: typing, editing keys, and bracketed paste
/// (linkC delivers a task as one paste and then Enter).
final class DshLineEditorTests: XCTestCase {
    private func feed(_ text: String, into editor: inout DshLineEditor) -> [DshLineEditor.Output] {
        Array(text.utf8).flatMap { editor.feed($0) }
    }

    func testTheEndOfTheInputSubmitsWhatWasCollectedEvenInsideAPaste() {
        var editor = DshLineEditor()
        _ = feed("\u{1b}[200~one\ntwo", into: &editor)
        XCTAssertEqual(editor.finishAtEndOfInput(), "one\ntwo")
        XCTAssertNil(editor.finishAtEndOfInput(), "taken once")
        _ = feed("typed", into: &editor)
        XCTAssertEqual(editor.finishAtEndOfInput(), "typed")
        XCTAssertNil(editor.finishAtEndOfInput())
    }

    func testTypingEchoesAndEnterSubmits() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("hi\r", into: &editor), [.echo("h"), .echo("i"), .echo("\r\n"), .submit("hi")])
    }

    func testBackspaceRemovesTheLastCharacterIncludingAMultiByteOne() {
        var editor = DshLineEditor()
        let outputs = feed("aé\u{7f}b\r", into: &editor)
        XCTAssertEqual(outputs.last, .submit("ab"))
        XCTAssertTrue(outputs.contains(.echo("\u{8} \u{8}")))
    }

    func testBackspaceOnAnEmptyLineDoesNothing() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("\u{7f}", into: &editor), [])
    }

    func testControlUClearsTheLine() {
        var editor = DshLineEditor()
        _ = feed("abc", into: &editor)
        XCTAssertEqual(feed("\u{15}x\r", into: &editor).last, .submit("x"))
    }

    func testControlDEndsTheInputOnlyOnAnEmptyLine() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("\u{4}", into: &editor), [.eof])
        XCTAssertEqual(feed("ab\u{4}\r", into: &editor).last, .submit("ab"), "a line being typed keeps it")
    }

    func testControlCAtThePromptDropsTheLine() {
        var editor = DshLineEditor()
        _ = feed("abc", into: &editor)
        XCTAssertEqual(feed("\u{3}", into: &editor), [.echo("^C\r\n"), .submit("")])
    }

    func testAPasteKeepsItsNewlinesAndOnlyEnterAfterItSubmits() {
        var editor = DshLineEditor()
        let outputs = feed("\u{1b}[200~line one\nline two\r\nline three\u{1b}[201~", into: &editor)
        XCTAssertFalse(outputs.contains { if case .submit = $0 { return true } else { return false } })
        XCTAssertEqual(feed("\r", into: &editor).last, .submit("line one\nline two\nline three"))
    }

    func testEscapeSequencesFromEditingKeysAreSwallowed() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("a\u{1b}[Ab\u{1b}[1;5Cc\r", into: &editor).last, .submit("abc"))
    }

    func testOtherControlCharactersAreIgnored() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("a\u{1}\u{2}b\r", into: &editor).last, .submit("ab"))
    }

    func testTheEditorStartsAFreshLineAfterASubmit() {
        var editor = DshLineEditor()
        XCTAssertEqual(feed("a\rb\r", into: &editor).filter { $0 == .submit("a") || $0 == .submit("b") },
                       [.submit("a"), .submit("b")])
    }
}
