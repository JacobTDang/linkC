import XCTest
@testable import LinkCKit

/// The REPL's input read from a pipe (a terminal is not available to a test): lines, paste, type-ahead
/// and the end of the input.
final class DshTerminalInputTests: XCTestCase {
    /// Kept so the read ends stay open for the length of the test.
    private var pipes: [Pipe] = []

    private func input(sending text: String) -> DshTerminalInput {
        let pipe = Pipe()
        pipes.append(pipe)
        pipe.fileHandleForWriting.write(Data(text.utf8))
        try? pipe.fileHandleForWriting.close()
        return DshTerminalInput(fd: pipe.fileHandleForReading.fileDescriptor, write: { _ in XCTFail("a pipe is not echoed to") })
    }

    func testEachSubmittedLineComesBackInOrderFromOneRead() {
        let source = input(sending: "one\rtwo\r")
        XCTAssertEqual(source.readLine(), "one")
        XCTAssertEqual(source.readLine(), "two", "bytes read past the first Enter wait for the next line")
        XCTAssertNil(source.readLine())
    }

    func testAPasteThenEnterIsOneLineWithItsNewlines() {
        let source = input(sending: "\u{1b}[200~first\nsecond\u{1b}[201~\r")
        XCTAssertEqual(source.readLine(), "first\nsecond")
        XCTAssertNil(source.readLine())
    }

    func testALineWithNoEnterIsStillALineAtTheEndOfTheInput() {
        let source = input(sending: "last words")
        XCTAssertEqual(source.readLine(), "last words")
        XCTAssertNil(source.readLine())
    }

    /// A paste whose end marker never came (the pipe closed first) is a task the user sent: it is submitted.
    func testAPasteThatNeverClosedIsSubmittedAtTheEndOfTheInput() {
        let source = input(sending: "\u{1b}[200~first\nsecond")
        XCTAssertEqual(source.readLine(), "first\nsecond")
        XCTAssertNil(source.readLine())
    }

    func testAPasteThatEndedWithNoEnterIsALineAtTheEndOfTheInput() {
        let source = input(sending: "\u{1b}[200~whole\u{1b}[201~")
        XCTAssertEqual(source.readLine(), "whole")
        XCTAssertNil(source.readLine())
    }

    func testAPasteCutOffInsideItsEndMarkerKeepsWhatCameBefore() {
        let source = input(sending: "\u{1b}[200~text\u{1b}[20")
        XCTAssertEqual(source.readLine(), "text")
    }

    func testAnEmptyPasteAtTheEndOfTheInputIsNothing() {
        XCTAssertNil(input(sending: "\u{1b}[200~").readLine())
    }

    func testControlDOnAnEmptyLineEndsTheInput() {
        let source = input(sending: "a\r\u{4}never read\r")
        XCTAssertEqual(source.readLine(), "a")
        XCTAssertNil(source.readLine())
    }

    func testAnEmptyInputIsTheEnd() {
        XCTAssertNil(input(sending: "").readLine())
    }

    func testNothingIsWatchedWhenTheInputIsNotATerminal() {
        let source = input(sending: "")
        source.beginRun(onInterrupt: { XCTFail("no terminal, no Ctrl-C") })
        source.endRun()
    }
}
