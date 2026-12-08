import XCTest
import Darwin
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

    /// SIGHUP and SIGTERM restore the terminal while the main thread may be doing the same.
    func testRestoreIsIdempotentAndSafeFromSeveralThreads() throws {
        var master: Int32 = -1, slave: Int32 = -1
        XCTAssertEqual(openpty(&master, &slave, nil, nil, nil), 0)
        defer { close(master); close(slave) }
        var before = termios()
        XCTAssertEqual(tcgetattr(slave, &before), 0)

        final class Writes: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [String] = []
            func add(_ text: String) { lock.lock(); all.append(text); lock.unlock() }
            var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return all }
        }
        let writes = Writes()
        let source = DshTerminalInput(fd: slave, write: { writes.add($0) })
        try source.enter()
        var raw = termios()
        XCTAssertEqual(tcgetattr(slave, &raw), 0)
        XCTAssertEqual(raw.c_lflag & tcflag_t(ICANON), 0, "raw mode while the chat runs")

        DispatchQueue.concurrentPerform(iterations: 16) { _ in source.restore() }
        source.restore()

        XCTAssertEqual(writes.snapshot, ["\u{1b}[?2004h", "\u{1b}[?2004l"], "bracketed paste is turned off once")
        var after = termios()
        XCTAssertEqual(tcgetattr(slave, &after), 0)
        let touched = tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        XCTAssertEqual(after.c_lflag & touched, before.c_lflag & touched, "the terminal's settings are back")
        XCTAssertNotEqual(after.c_lflag & tcflag_t(ICANON), 0)
    }

    func testNothingIsWatchedWhenTheInputIsNotATerminal() {
        let source = input(sending: "")
        source.beginRun(onInterrupt: { XCTFail("no terminal, no Ctrl-C") })
        source.endRun()
    }
}
