import AppKit
import SwiftTerm
import XCTest
@testable import LinkCKit

private final class TerminalTitleRecorder: NSObject, LocalProcessTerminalViewDelegate {
    var title: String?

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { self.title = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {}
}

/// A window whose visibility a test flips — shown, ordered out, or on but covered — without asking
/// AppKit to put anything on screen.
private final class SwitchableTestWindow: NSWindow {
    enum Presence { case shown, occluded, hidden }
    var presence = Presence.shown

    override var isVisible: Bool { presence != .hidden }
    override var occlusionState: NSWindow.OcclusionState { presence == .shown ? [.visible] : [] }
}

/// What a terminal shows and which modes it is in: everything a mangled stream would change.
private struct TerminalContent: Equatable {
    var rows: [String]
    var cursorColumn: Int
    var cursorRow: Int
    var bracketedPasteMode: Bool
    var applicationCursor: Bool
    var synchronizedOutputActive: Bool

    init(_ terminal: Terminal) {
        rows = (0..<terminal.rows).map { terminal.getLine(row: $0)?.translateToString(trimRight: true) ?? "" }
        let cursor = terminal.getCursorLocation()
        cursorColumn = cursor.x
        cursorRow = cursor.y
        bracketedPasteMode = terminal.bracketedPasteMode
        applicationCursor = terminal.applicationCursor
        synchronizedOutputActive = terminal.synchronizedOutputActive
    }
}

@MainActor
extension TerminalSessionTests {

    func testDetachedFeedUpdatesModelWithoutSchedulingDisplayWork() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        let titleRecorder = TerminalTitleRecorder()
        view.processDelegate = titleRecorder
        settleInitialDisplay(of: view)

        let output = "\u{1b}]0;detached title\u{7}alpha\r\nbeta\u{1b}[?2004h"
        view.dataReceived(slice: Array(output.utf8)[...])

        let terminal = view.getTerminal()
        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "alpha")
        XCTAssertEqual(terminal.getLine(row: 1)?.translateToString(trimRight: true), "beta")
        XCTAssertEqual(terminal.getCursorLocation().y, 1)
        XCTAssertTrue(terminal.bracketedPasteMode)
        XCTAssertEqual(titleRecorder.title, "detached title")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotNil(terminal.getUpdateRange(),
                        "detached output must remain dirty until attachment, not be consumed by updateDisplay")
    }

    func testDetachedFeedRequestsFullDisplayWhenReattached() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        settleInitialDisplay(of: view)
        view.dataReceived(slice: Array("reattached content".utf8)[...])
        XCTAssertNotNil(view.getTerminal().getUpdateRange())

        let host = TerminalHostView(frame: view.bounds)
        let window = SwitchableTestWindow(
            contentRect: view.bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.show(view)

        XCTAssertEqual(view.getTerminal().getUpdateRange()?.endY, view.getTerminal().rows,
                       "reattaching must invalidate the full terminal before drawing")
        XCTAssertTrue(waitUntil(timeout: 2) { view.getTerminal().getUpdateRange() == nil },
                      "reattaching must run the deferred full redraw")
        XCTAssertEqual(view.getTerminal().getLine(row: 0)?.translateToString(trimRight: true), "reattached content")
        window.orderOut(nil)
    }

    func testDetachedSynchronizedOutputKeepsItsDirtyRange() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        settleInitialDisplay(of: view)

        let output = "\u{1b}[?2026hwrapped output\u{1b}[?2026l"
        view.dataReceived(slice: Array(output.utf8)[...])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertNotNil(view.getTerminal().getUpdateRange(),
                        "synchronized-output end must not schedule a display pass while detached")
    }

    func testHiddenWindowDefersDisplayAndRedrawsWhenShownAgain() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        let host = TerminalHostView(frame: view.bounds)
        let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.show(view)
        settleInitialDisplay(of: view)

        window.orderOut(nil)
        view.dataReceived(slice: Array("hidden output".utf8)[...])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotNil(view.getTerminal().getUpdateRange(),
                        "an ordered-out panel must not consume terminal display work")

        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(waitUntil(timeout: 2) { view.getTerminal().getUpdateRange() == nil },
                      "showing the panel must render output deferred while it was hidden")
        window.orderOut(nil)
    }

    func testOccludedWindowDefersDisplayAndRedrawsWhenUncovered() {
        let (view, window) = terminalView(in: .shown)
        settleInitialDisplay(of: view)

        window.presence = .occluded
        view.dataReceived(slice: bytes("covered output"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotNil(view.getTerminal().getUpdateRange(),
                        "a window that is on but covered must not consume terminal display work")

        setPresence(.shown, of: window)
        XCTAssertTrue(waitUntil(timeout: 2) { view.getTerminal().getUpdateRange() == nil },
                      "uncovering the window must render output deferred while it was covered")
    }

    func testReattachRestoresTheSynchronizedOutputModeAFrameLeftOn() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()

        view.dataReceived(slice: bytes("\u{1b}[?2026hhalf a frame"))
        XCTAssertFalse(terminal.synchronizedOutputActive, "the toggle must not reach SwiftTerm while hidden")

        setPresence(.shown, of: window)
        XCTAssertTrue(terminal.synchronizedOutputActive, "the app is mid-frame, so SwiftTerm must be once shown")
        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "half a frame")

        view.dataReceived(slice: bytes("\u{1b}[?2026l"))
        XCTAssertFalse(terminal.synchronizedOutputActive, "the app's own end of frame must still reach SwiftTerm")
    }

    func testReattachEndsAFrameThatFinishedWhileHidden() {
        let (view, window) = terminalView(in: .shown)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026hstart"))
        XCTAssertTrue(terminal.synchronizedOutputActive)

        setPresence(.hidden, of: window)
        view.dataReceived(slice: bytes("end\u{1b}[?2026l"))
        setPresence(.shown, of: window)

        XCTAssertFalse(terminal.synchronizedOutputActive, "the frame ended while hidden; SwiftTerm must not wait it out")
        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "startend")
    }

    func testAFrameThatEndedWhileShownIsNotRevivedByLaterHiddenOutput() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026hone"))
        setPresence(.shown, of: window)
        XCTAssertTrue(terminal.synchronizedOutputActive)
        view.dataReceived(slice: bytes("\u{1b}[?2026l"))
        XCTAssertFalse(terminal.synchronizedOutputActive)

        setPresence(.hidden, of: window)
        view.dataReceived(slice: bytes("two"))
        setPresence(.shown, of: window)

        XCTAssertFalse(terminal.synchronizedOutputActive,
                       "the app is not mid-frame; display and echo must not stall on SwiftTerm's timeout")
        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "onetwo")
    }

    func testAToggleSplitAcrossHiddenChunksIsStillFiltered() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()

        view.dataReceived(slice: bytes("abc\u{1b}[?20"))
        view.dataReceived(slice: bytes("26h def"))
        XCTAssertFalse(terminal.synchronizedOutputActive)
        setPresence(.shown, of: window)

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abc def")
        XCTAssertTrue(terminal.synchronizedOutputActive)
    }

    /// The stream reaches a hidden terminal in whatever pieces the PTY read it in. Cut at every byte
    /// (and, for a shorter stream, at every pair of bytes), the terminal that is then shown must
    /// match one that parsed the whole stream, toggles and all: the withheld toggles restored, every
    /// other private mode and escape sequence intact. What arrives after the terminal is shown
    /// follows on from whatever the hidden stretch left held, so it is part of the comparison.
    func testHiddenOutputSplitAnywhereEndsUpAsTheUnsplitStreamWould() {
        let host = TerminalHostView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        let window = SwitchableTestWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host

        func hiddenThenShown(_ chunks: [ArraySlice<UInt8>], then shownOutput: ArraySlice<UInt8>) -> TerminalContent {
            window.presence = .hidden
            let view = LinkCTerminalView(frame: host.bounds)
            host.show(view)
            for chunk in chunks { view.dataReceived(slice: chunk) }
            setPresence(.shown, of: window)
            view.dataReceived(slice: shownOutput)
            return TerminalContent(view.getTerminal())
        }

        let esc = "\u{1b}"
        let cases: [(stream: String, then: String, everyPair: Bool)] = [
            ("\(esc)[?2026hab\(esc)[?2004h\(esc)[?1h\(esc)[31mcd\(esc)[0m\r\n\(esc)[?2026lef\(esc)[?2026h",
             "gh\(esc)[?2026l", false),
            ("\(esc)[?2026hgh\(esc)[?2026lij\(esc)[?25l\(esc)[?2026hkl\(esc)[?20", "04hxyz", false),
            ("\(esc)[?2026hab\(esc)[?2004hcd\(esc)[?2026lef", "gh", true),
        ]

        for (stream, then, everyPair) in cases.map({ (bytes($0.stream), bytes($0.then), $0.everyPair) }) {
            let whole = LinkCTerminalView(frame: host.bounds).getTerminal()
            whole.feed(buffer: stream)
            whole.feed(buffer: then)
            let expected = TerminalContent(whole)
            XCTAssertFalse(expected.rows[0].isEmpty, "the reference must have parsed something")

            var differing: [String] = []
            for first in 0...stream.count {
                if hiddenThenShown([stream[..<first], stream[first...]], then: then) != expected {
                    differing.append("\(first)")
                }
                guard everyPair else { continue }
                for second in first...stream.count {
                    if hiddenThenShown([stream[..<first], stream[first..<second], stream[second...]], then: then) != expected {
                        differing.append("\(first),\(second)")
                    }
                }
            }
            XCTAssertEqual(differing, [],
                           "cuts that changed what \(String(decoding: stream, as: UTF8.self).debugDescription) shows")
        }
        window.presence = .hidden
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    func testAnEscapeHeldAtReattachStillStartsTheSequenceItBegan() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}"))

        setPresence(.shown, of: window)
        view.dataReceived(slice: bytes("[31mred"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcred",
                       "the mode change must not land inside the sequence the held escape begins")
    }

    /// Any control sequence a hidden chunk ends inside is held, not only one that could still be a
    /// toggle: the mode restored on reattach must never land inside it.
    func testAnUnfinishedControlSequenceHeldAtReattachCompletesUntouched() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}[3"))

        setPresence(.shown, of: window)
        view.dataReceived(slice: bytes("1mred"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcred",
                       "the mode change must not land inside the colour sequence the hidden chunk ended in")
    }

    /// The same for a sequence that starts like a toggle and runs on past it (`ESC [ ? 20263`).
    func testAnUnfinishedSequenceThatOutgrowsATogglePrefixIsHeldToo() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}[?20263"))

        setPresence(.shown, of: window)
        view.dataReceived(slice: bytes("hxyz"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcxyz")
    }

    func testAPartialToggleHeldAtReattachCompletesAsAnotherMode() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}[?20"))

        setPresence(.shown, of: window)
        view.dataReceived(slice: bytes("04hxyz"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcxyz")
        XCTAssertTrue(terminal.bracketedPasteMode, "the sequence held over must still enable bracketed paste")
        XCTAssertTrue(terminal.synchronizedOutputActive)
    }

    func testAPartialToggleHeldAtReattachCompletesAsTheEndOfTheFrame() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}[?2026"))

        setPresence(.shown, of: window)
        XCTAssertTrue(terminal.synchronizedOutputActive)
        view.dataReceived(slice: bytes("lxyz"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcxyz")
        XCTAssertFalse(terminal.synchronizedOutputActive)
    }

    func testOutputArrivingShownBeforeTheVisibilityNoticeStillGetsTheHeldEscape() {
        let (view, window) = terminalView(in: .hidden)
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026habc\u{1b}"))

        window.presence = .shown
        view.dataReceived(slice: bytes("[31mred"))

        XCTAssertEqual(terminal.getLine(row: 0)?.translateToString(trimRight: true), "abcred",
                       "shown output must first receive what hidden output left held")
        XCTAssertTrue(terminal.synchronizedOutputActive)
    }

    // MARK: - What a frame redraws

    /// A frame of synchronized output that changes one line, in the middle of a full screen.
    private static let oneLineFrame = "\u{1b}[?2026h\u{1b}[6;1H\u{1b}[2Kworking 12s\u{1b}[?2026l"

    /// A shown terminal with a line of text on every row, the cursor on the sixth, and nothing left to draw.
    private func filledTerminal() -> LinkCTerminalView {
        let (view, window) = terminalView(in: .shown)
        // Also what keeps the window for as long as the test runs.
        addTeardownBlock { @MainActor in window.presence = .hidden }
        let rows = (1...view.getTerminal().rows).map { "\u{1b}[\($0);1Hrow \($0)" }.joined()
        view.dataReceived(slice: bytes(rows + "\u{1b}[6;1H"))
        view.getTerminal().clearUpdateRange()
        return view
    }

    /// SwiftTerm marks the whole screen dirty at the end of every frame. An agent at work ends a frame for each
    /// step of its spinner, so the whole terminal was drawn again to change one line.
    func testAFrameRedrawsOnlyTheRowsItChanged() {
        let view = filledTerminal()

        view.dataReceived(slice: bytes(Self.oneLineFrame))

        let range = view.getTerminal().getUpdateRange()
        XCTAssertEqual(range?.startY, 5)
        XCTAssertEqual(range?.endY, 5)
        XCTAssertEqual(view.getTerminal().getLine(row: 5)?.translateToString(trimRight: true), "working 12s")
        XCTAssertFalse(view.getTerminal().synchronizedOutputActive)
    }

    /// SwiftTerm marks the rows the cursor leaves and enters too, so a frame costs the rows between the line it
    /// changed and the prompt the cursor rests on, not the screen.
    func testAFrameAlsoRedrawsTheRowsTheCursorPassed() {
        let view = filledTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026h\u{1b}[2Kworking\u{1b}[10;1H\u{1b}[?2026l"))
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.startY, 5)
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.endY, 9)
    }

    /// Scrolled back, the rows SwiftTerm marks are not where the reader sees them, so the whole screen is drawn.
    func testAFrameRedrawsTheWholeScreenWhileScrolledBack() {
        let view = filledTerminal()
        let terminal = view.getTerminal()
        view.dataReceived(slice: bytes("\u{1b}[999;1H" + String(repeating: "\r\nmore", count: 10)))
        view.scrollUp(lines: 3)
        terminal.clearUpdateRange()

        view.dataReceived(slice: bytes(Self.oneLineFrame))
        XCTAssertEqual(terminal.getUpdateRange()?.startY, 0)
        XCTAssertEqual(terminal.getUpdateRange()?.endY, terminal.rows - 1)

        view.scrollDown(lines: 3)
        view.dataReceived(slice: bytes("\u{1b}[6;1H"))
        terminal.clearUpdateRange()
        view.dataReceived(slice: bytes(Self.oneLineFrame))
        XCTAssertEqual(terminal.getUpdateRange()?.startY, 5, "back at the bottom, only the changed row is drawn")
        XCTAssertEqual(terminal.getUpdateRange()?.endY, 5)
    }

    func testAFrameThatChangesNothingRedrawsNothing() {
        let view = filledTerminal()
        view.dataReceived(slice: bytes("\u{1b}[?2026h\u{1b}[?2026l"))
        XCTAssertNil(view.getTerminal().getUpdateRange())
    }

    /// The PTY hands a frame over in whatever pieces it was read in, its closing toggle included.
    func testAFrameCutAnywhereRedrawsTheSameRows() {
        let view = filledTerminal()
        let frame = bytes(Self.oneLineFrame)
        for cut in 1..<frame.count {
            view.getTerminal().clearUpdateRange()
            view.dataReceived(slice: frame[..<cut])
            view.dataReceived(slice: frame[cut...])
            XCTAssertEqual(view.getTerminal().getUpdateRange()?.startY, 5, "cut at \(cut)")
            XCTAssertEqual(view.getTerminal().getUpdateRange()?.endY, 5, "cut at \(cut)")
        }
    }

    /// Two frames in one read, and output around them, all wait for the same display pass.
    func testFramesReadTogetherRedrawTheRowsOfAll() {
        let view = filledTerminal()
        view.dataReceived(slice: bytes("\u{1b}[3;1Hx\u{1b}[?2026h\u{1b}[5;1Hx\u{1b}[?2026l\u{1b}[?2026h\u{1b}[8;1Hx\u{1b}[?2026l\u{1b}[9;1Hx"))
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.startY, 2)
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.endY, 8)
    }

    /// Whatever a frame does to the screen, every row that looks different after it is among those redrawn.
    func testEveryRowAFrameChangesIsRedrawn() {
        let esc = "\u{1b}"
        let frames: [(name: String, output: String)] = [
            ("a new line at the bottom scrolls", "\(esc)[999;1H\r\nnew"),
            ("several lines at the bottom scroll", "\(esc)[999;1H\r\na\r\nb\r\nc"),
            ("a long line wraps", "\(esc)[4;1H" + String(repeating: "w", count: 300)),
            ("lines inserted", "\(esc)[4;1H\(esc)[3L"),
            ("lines deleted", "\(esc)[4;1H\(esc)[3M"),
            ("a region scrolled up", "\(esc)[3;9r\(esc)[2S\(esc)[r"),
            ("a region scrolled down", "\(esc)[3;9r\(esc)[2T\(esc)[r"),
            ("a new line at the bottom of a region", "\(esc)[3;9r\(esc)[9;1H\n\(esc)[r"),
            ("reverse index at the top", "\(esc)[1;1H\(esc)M"),
            ("the screen erased", "\(esc)[2J"),
            ("erased to the end", "\(esc)[7;2H\(esc)[J"),
            ("erased to the start", "\(esc)[7;2H\(esc)[1J"),
            ("a line erased in part", "\(esc)[7;2H\(esc)[K"),
            ("characters inserted", "\(esc)[7;1H\(esc)[4@"),
            ("characters deleted", "\(esc)[7;1H\(esc)[2P"),
            ("characters erased", "\(esc)[7;1H\(esc)[2X"),
            ("only a colour", "\(esc)[7;1H\(esc)[31mrow 7\(esc)[0m"),
            ("the alternate screen opened", "\(esc)[?1049h\(esc)[2;1Hhello"),
            ("the lines above rewritten", "\(esc)[12;1H" + String(repeating: "\(esc)[2K\(esc)[1A", count: 4) + "\(esc)[Gx\r\ny"),
            ("the screen filled with a test pattern", "\(esc)#8"),
            ("a full reset", "\(esc)c"),
        ]
        /// Text and colours of each row on screen.
        func look(_ terminal: Terminal) -> [String] {
            (0..<terminal.rows).map { row in
                guard let line = terminal.getLine(row: row) else { return "" }
                return (0..<terminal.cols).map { "\(line[$0].getCharacter())\(line[$0].attribute)" }.joined()
            }
        }
        for (name, output) in frames {
            let view = filledTerminal()
            let terminal = view.getTerminal()
            let before = look(terminal)
            view.dataReceived(slice: bytes("\(esc)[?2026h" + output + "\(esc)[?2026l"))
            let after = look(terminal)
            let changed = before.indices.filter { before[$0] != after[$0] }
            XCTAssertFalse(changed.isEmpty, "\(name): the frame must change something to be a test")
            guard let range = terminal.getUpdateRange() else {
                XCTFail("\(name): nothing is redrawn")
                continue
            }
            XCTAssertEqual(changed.filter { !(range.startY...range.endY).contains($0) }, [], "\(name): rows changed and not redrawn")
        }
    }

    /// Stacked accents reach into the row above, so that row is drawn too, up to the top of the terminal.
    func testTheRowAboveIsDrawnWithTheRowsThatChanged() {
        let bounds = NSRect(x: 0, y: 0, width: 700, height: 400)
        XCTAssertEqual(LinkCTerminalView.withRowAbove(NSRect(x: 0, y: 100, width: 700, height: 32), rowHeight: 16, in: bounds),
                       NSRect(x: 0, y: 100, width: 700, height: 49))
        XCTAssertEqual(LinkCTerminalView.withRowAbove(NSRect(x: 0, y: 380, width: 700, height: 16), rowHeight: 16, in: bounds),
                       NSRect(x: 0, y: 380, width: 700, height: 20))
    }

    /// What was already waiting to be drawn when the frame began is still drawn.
    func testAFrameKeepsWhatWasWaitingToBeDrawn() {
        let view = filledTerminal()
        view.getTerminal().updateFullScreen()
        view.dataReceived(slice: bytes(Self.oneLineFrame))
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.startY, 0)
        XCTAssertEqual(view.getTerminal().getUpdateRange()?.endY, view.getTerminal().rows)
    }

    // MARK: - Plain text

    /// What is drawn dim (a placeholder) is not text anyone typed: the plain rows leave it out, one row for each row
    /// of the snapshot. What is drawn inverse is text, and an empty cell, such as the one after a wide character,
    /// is a space.
    func testPlainRowsBlankWhatIsDrawnDimAndStayAlignedWithTheSnapshot() {
        let session = TerminalSession(id: "test-plain-rows", cwd: "/tmp", title: "plain")
        session.terminalView.feed(text: "typed \u{1b}[2mdim\u{1b}[22m \u{1b}[7mcur\u{1b}[27m end\r\n")
        session.terminalView.feed(text: "\u{1b}[2monly dim\u{1b}[22m\r\n\r\n")
        session.terminalView.feed(text: "wide 修复\u{1b}[2m修复\u{1b}[22m")

        XCTAssertEqual(session.screenSnapshot().rows.count, 3)
        XCTAssertEqual(session.plainRows(), ["typed     cur end", "        ", "wide 修 复" + String(repeating: " ", count: 5)])
    }

    func testPlainRowsOfASessionNeverStartedAreEmpty() {
        XCTAssertEqual(TerminalSession(id: "test-plain-none", cwd: "/tmp", title: "plain").plainRows(), [])
    }

    // MARK: - User input

    func testKeysTypedIntoTheViewAreReportedAsUserInput() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        var reports = 0
        view.onUserInput = { reports += 1 }

        view.send(txt: "hello")

        XCTAssertEqual(reports, 1)
    }

    func testTextLinkCTypesIsNotUserInput() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        var reports = 0
        view.onUserInput = { reports += 1 }

        view.sendingOwnInput {
            view.send(txt: "linkC's brief")
            view.send(data: bytes("\r"))
        }
        XCTAssertEqual(reports, 0)

        view.send(txt: "then the user")
        XCTAssertEqual(reports, 1, "the mark ends with the injection")
    }

    /// A program's queries (device status, attributes) are answered by the terminal itself, and
    /// those replies travel the same way keys do.
    func testTheTerminalsOwnRepliesAreNotUserInput() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        var reports = 0
        view.onUserInput = { reports += 1 }

        view.dataReceived(slice: bytes("\u{1b}[5n\u{1b}[c\u{1b}[6n"))

        XCTAssertEqual(reports, 0)
    }

    /// The running program, here the test runner, reached through a link: refused before anything forks.
    func testTheRunningProgramIsNeverStartedInATerminal() throws {
        let own = try XCTUnwrap(Bundle.main.executablePath)
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-self-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: own)
        defer { try? FileManager.default.removeItem(at: link) }
        let session = TerminalSession(id: "test-self", cwd: "/tmp", title: "self")

        XCTAssertThrowsError(try session.start(executable: link.path, args: [], env: [:])) { error in
            XCTAssertTrue(String(describing: error).contains("linkC itself"), String(describing: error))
        }
        XCTAssertEqual(session.processId, -1, "nothing was spawned")
    }

    func testTextInjectedThroughASessionIsNotUserInputButKeysAre() async throws {
        let session = TerminalSession(id: "test-user-input", cwd: "/tmp", title: "cat")
        try session.start(executable: "/bin/cat", args: [], env: [:])
        defer { session.terminate() }
        var reports = 0
        session.onUserInput = { reports += 1 }

        session.sendInput("injected by linkc")
        let echoed = await waitForOutput(session: session, containing: "injected by linkc", timeout: 3.0)
        XCTAssertTrue(echoed, "the input plan never finished: \(session.recentOutput(lines: 10))")
        XCTAssertEqual(reports, 0, "linkC's own injection is not the user typing")

        session.terminalView.send(txt: "u")
        XCTAssertEqual(reports, 1)
    }

    /// Over a full-screen program with no mouse reporting (agy's TUI) the wheel still reaches the program,
    /// as arrow keys; it is only not reported as the user typing.
    func testTheWheelStillReachesAFullScreenProgramButIsNotUserInput() async throws {
        let session = TerminalSession(id: "test-wheel", cwd: "/tmp", title: "cat")
        try session.start(executable: "/bin/cat", args: [], env: [:])
        defer { session.terminate() }
        var reports = 0
        session.onUserInput = { reports += 1 }
        session.terminalView.feed(text: "\u{1b}[?1049h")   // the program switches to the alternate screen

        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
        session.terminalView.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))

        let echoed = await waitForOutput(session: session, containing: "[A", timeout: 3.0)
        XCTAssertTrue(echoed, "the up arrow never reached the program: \(session.recentOutput(lines: 10))")
        XCTAssertEqual(reports, 0, "scrolling is not the user typing")
    }

    func testManagerRetainsTerminatingSessionUntilChildIsReaped() async throws {
        let manager = TerminalSessionManager()
        var session: TerminalSession? = manager.makeSession(
            id: "reap-on-close",
            cwd: FileManager.default.currentDirectoryPath,
            title: "delayed exit"
        )
        try session?.start(
            executable: "/bin/sh",
            args: ["-c", "trap '' TERM; sleep 1"],
            env: [:]
        )
        let pid = try XCTUnwrap(session?.processId)
        try await Task.sleep(for: .milliseconds(100))

        manager.terminate("reap-on-close")
        session = nil
        XCTAssertTrue(manager.sessions.isEmpty, "the closed terminal must disappear from the UI immediately")

        // `waitid` with WNOWAIT looks without reaping: a zombie is still there to see, and ECHILD means
        // SwiftTerm has reaped it. The test's own `waitpid` could reap it first and hide the answer.
        let deadline = ContinuousClock.now + .seconds(5)
        var reaped = false
        repeat {
            var info = siginfo_t()
            errno = 0
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1, errno == ECHILD {
                reaped = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        if !reaped {
            var status: Int32 = 0
            kill(pid, SIGKILL)
            waitpid(pid, &status, 0)
        }
        XCTAssertTrue(reaped, "the closed terminal's child was still a zombie or still running at the deadline")
    }

    func testManagerReleasesTerminatingSessionAfterChildExit() async throws {
        let manager = TerminalSessionManager()
        var session: TerminalSession? = manager.makeSession(
            id: "release-on-exit",
            cwd: FileManager.default.currentDirectoryPath,
            title: "delayed exit"
        )
        weak let weakSession = session
        try session?.start(executable: "/bin/sh", args: ["-c", "trap '' TERM; sleep 1"], env: [:])

        manager.terminate("release-on-exit")
        session = nil
        let deadline = ContinuousClock.now + .seconds(5)
        while weakSession != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(weakSession, "the manager must release a terminating session after SwiftTerm reaps its child")
    }

    func testAOneLineMessageWaitsForTheSettleThenSubmitsOnce() {
        XCTAssertEqual(TerminalSession.inputPlan(for: "[linkC task X] done (unverified)\n", negotiatedPaste: true),
                       [.text("[linkC task X] done (unverified)"), .wait(milliseconds: TerminalSession.pasteSettleMilliseconds), .submit])
        XCTAssertEqual(TerminalSession.inputPlan(for: "ls\r\n", negotiatedPaste: false),
                       [.text("ls"), .wait(milliseconds: TerminalSession.pasteSettleMilliseconds), .submit])
    }

    func testAMultiLineMessagePastesThenSubmitsOnceAfterTheSettle() {
        XCTAssertEqual(TerminalSession.inputPlan(for: "a\nb", negotiatedPaste: true),
                       [.pasteStart, .text("a\nb"), .pasteEnd, .wait(milliseconds: TerminalSession.pasteSettleMilliseconds), .submit])
    }

    func testARawShellGetsMultiLineTextAsIs() {
        XCTAssertEqual(TerminalSession.inputPlan(for: "a\nb", negotiatedPaste: false), [.text("a\nb"), .submit])
    }

    func testEveryPlanSubmitsExactlyOnce() {
        for (text, paste) in [("x", true), ("x", false), ("a\nb", true), ("a\nb", false), ("", true)] {
            XCTAssertEqual(TerminalSession.inputPlan(for: text, negotiatedPaste: paste).filter { $0 == .submit }.count, 1, "\(text) \(paste)")
        }
    }

    func testAPasteOnlyPlanPastesTheTextAndNeverSubmits() {
        XCTAssertEqual(TerminalSession.pastePlan(for: "hello world", negotiatedPaste: true),
                       [.pasteStart, .text("hello world"), .pasteEnd])
    }

    func testAPasteOnlyPlanWithoutBracketedPasteTypesTheTextAsIs() {
        XCTAssertEqual(TerminalSession.pastePlan(for: "hello world", negotiatedPaste: false), [.text("hello world")])
    }

    func testAPasteOnlyPlanKeepsATrailingSpace() {
        XCTAssertEqual(TerminalSession.pastePlan(for: "two ", negotiatedPaste: true), [.pasteStart, .text("two "), .pasteEnd])
    }

    func testAPasteOnlyPlanSendsNoReturnWhateverItIsGiven() {
        for text in ["hi", "a\nb", "a\r\nb", "a\rb", "trailing\n", "\n", "  "] {
            for paste in [true, false] {
                let plan = TerminalSession.pastePlan(for: text, negotiatedPaste: paste)
                XCTAssertFalse(plan.contains(.submit), "\(text.debugDescription) \(paste)")
                XCTAssertFalse(plan.contains { if case .wait = $0 { true } else { false } }, "no settle: nothing is submitted after it")
                for case .text(let typed) in plan {
                    XCTAssertFalse(typed.contains("\r") || typed.contains("\n"), "\(text.debugDescription) \(paste) sent \(typed.debugDescription)")
                }
            }
        }
    }

    func testAPasteOnlyPlanTurnsLineBreaksIntoSpacesAndOfNothingIsNothing() {
        XCTAssertEqual(TerminalSession.pastePlan(for: "a\nb", negotiatedPaste: true), [.pasteStart, .text("a b"), .pasteEnd])
        XCTAssertEqual(TerminalSession.pastePlan(for: "", negotiatedPaste: true), [])
        XCTAssertEqual(TerminalSession.pastePlan(for: "", negotiatedPaste: false), [])
    }

    func testOneLineInputEchoesExactlyOneReturnAfterTheSettle() async throws {
        let session = TerminalSession(id: "return-once", cwd: FileManager.default.currentDirectoryPath, title: "cat")
        try session.start(executable: "/bin/sh", args: ["-c", "stty -echo; printf '\\033[?2004h'; exec /bin/cat"], env: [:])
        defer { session.terminate() }
        for _ in 0..<100 {
            if session.acceptsPaste { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(session.acceptsPaste)
        let initialRow = session.terminalView.getTerminal().getCursorLocation().y
        session.sendInput("one submission\r\n")
        try await Task.sleep(for: .milliseconds(TerminalSession.pasteSettleMilliseconds + 400))
        XCTAssertTrue(session.recentOutput(lines: 10).contains("one submission"))
        XCTAssertEqual(session.terminalView.getTerminal().getCursorLocation().y - initialRow, 1)
    }

    func testTwoBackToBackSendInputCallsNeverInterleave() async throws {
        // A second `sendInput` arriving during the first plan's 300 ms settle must not write its
        // text until the first plan's submit has gone out. `tee` captures the raw bytes written
        // to the pty in order, so an interleaved delivery (text1text2\r\r) is distinguishable
        // from the required text1\rtext2\r.
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-interleave-\(UUID().uuidString)")
        let session = TerminalSession(id: "interleave", cwd: FileManager.default.currentDirectoryPath, title: "cat")
        try session.start(executable: "/bin/sh",
                           args: ["-c", "stty raw -echo; printf '\\033[?2004h'; exec /usr/bin/tee '\(capture.path)'"],
                           env: [:])
        defer {
            session.terminate()
            try? FileManager.default.removeItem(at: capture)
        }
        for _ in 0..<100 {
            if session.acceptsPaste { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(session.acceptsPaste)

        session.sendInput("text1")
        session.sendInput("text2")

        try await Task.sleep(for: .milliseconds(2 * TerminalSession.pasteSettleMilliseconds + 600))
        let received = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertEqual(received, "text1\rtext2\r",
                        "the second delivery must wait for the first plan's submit, never interleave")
    }

    /// A dialog is answered with bare keys: a digit or an arrow must not be followed by the Return a message gets.
    func testAKeyPlanSendsEachKeyAloneWithAGapBetween() {
        XCTAssertEqual(TerminalSession.keyPlan(for: ["\r"]), [.keys("\r")])
        XCTAssertEqual(TerminalSession.keyPlan(for: ["\u{1b}[B", "\r"]),
                       [.keys("\u{1b}[B"), .wait(milliseconds: TerminalSession.keyGapMilliseconds), .keys("\r")])
        XCTAssertEqual(TerminalSession.keyPlan(for: []), [])
    }

    func testKeysReachTheChildAsTheyAreAndQueueBehindWhatIsAlreadyBeingSent() async throws {
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("terminal-keys-\(UUID().uuidString)")
        let session = TerminalSession(id: "keys", cwd: FileManager.default.currentDirectoryPath, title: "cat")
        try session.start(executable: "/bin/sh",
                           args: ["-c", "stty raw -echo; printf '\\033[?2004h'; exec /usr/bin/tee '\(capture.path)'"],
                           env: [:])
        defer {
            session.terminate()
            try? FileManager.default.removeItem(at: capture)
        }
        for _ in 0..<100 {
            if session.acceptsPaste { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(session.acceptsPaste)

        XCTAssertTrue(session.sendInput("text"))
        XCTAssertTrue(session.sendKeys(["2", "\u{1b}[B"]))

        try await Task.sleep(for: .milliseconds(TerminalSession.pasteSettleMilliseconds + 800))
        XCTAssertEqual(try String(contentsOf: capture, encoding: .utf8), "text\r2\u{1b}[B",
                       "the keys wait for the message's Return, and no Return follows them")
    }

    func testKeysSentToAnUnstartedSessionAreRefused() {
        let session = TerminalSession(id: "keys-unstarted", cwd: "/tmp", title: "unstarted")
        XCTAssertFalse(session.sendKeys(["\r"]))
    }

    func testSendInputBeforeStartIsSafeNoOp() {
        let session = TerminalSession(id: "test-unstarted", cwd: "/tmp", title: "unstarted")
        // Calling sendInput on an unstarted session must be a safe no-op.
        session.sendInput("echo unstarted")
        XCTAssertEqual(session.recentOutput(lines: 5), "")
        session.terminate()
    }

    func testSendInputWithLiveProcessAppendsNewlineAndEchoes() async throws {
        let session = TerminalSession(id: "test-cat-live", cwd: "/tmp", title: "cat")
        try session.start(executable: "/bin/cat", args: [], env: [:])

        // Input without trailing newline — sendInput must append '\n'
        session.sendInput("hello linkc pty")

        let matched = await waitForOutput(session: session, containing: "hello linkc pty", timeout: 3.0)
        XCTAssertTrue(matched, "Expected terminal output to contain 'hello linkc pty', got: \(session.recentOutput(lines: 10))")

        // Input already ending in newline — sendInput must not duplicate or corrupt
        session.sendInput("second line with newline\n")
        let matchedSecond = await waitForOutput(session: session, containing: "second line with newline", timeout: 3.0)
        XCTAssertTrue(matchedSecond, "Expected terminal output to contain second line, got: \(session.recentOutput(lines: 10))")

        session.terminate()
    }

    func testSendInputAfterTerminationIsSafeNoOp() async throws {
        let session = TerminalSession(id: "test-cat-term", cwd: "/tmp", title: "cat")
        try session.start(executable: "/bin/cat", args: [], env: [:])
        session.terminate()

        // Wait brief moment for process termination to reap
        try? await Task.sleep(for: .milliseconds(500))

        // Sending input to terminated session must be safe no-op
        session.sendInput("should not be sent")
    }

    func testManagerSendInputRoutesToSession() async throws {
        let manager = TerminalSessionManager()
        let session = manager.makeSession(id: "mgr-cat", cwd: "/tmp", title: "cat")
        try session.start(executable: "/bin/cat", args: [], env: [:])

        manager.sendInput(sessionId: "mgr-cat", text: "manager message")

        let matched = await waitForOutput(session: session, containing: "manager message", timeout: 3.0)
        XCTAssertTrue(matched, "Expected output via manager to contain 'manager message', got: \(session.recentOutput(lines: 10))")

        manager.terminate("mgr-cat")
    }

    func testManagerSendInputUnknownSessionIsSafeNoOp() {
        let manager = TerminalSessionManager()
        // Must not crash or throw on non-existent session id
        manager.sendInput(sessionId: "non-existent-id", text: "nowhere")
        XCTAssertTrue(manager.sessions.isEmpty)
    }

    func testSendInputCarriageReturnSubmitsInteractiveShellCommand() async throws {
        let session = TerminalSession(id: "test-sh-live", cwd: "/tmp", title: "sh")
        try session.start(executable: "/bin/sh", args: [], env: [:])

        // Send input without any newline — sendInput must submit via Return (cmdRet / insertNewline)
        session.sendInput("echo __AUTO_SUBMITTED__")

        let matched = await waitForOutput(session: session, containing: "__AUTO_SUBMITTED__", timeout: 3.0)
        XCTAssertTrue(matched, "Expected shell to autonomously execute command and output '__AUTO_SUBMITTED__', got: \(session.recentOutput(lines: 10))")

        // Send input with trailing CR/LF
        session.sendInput("echo __WITH_CRLF__\r\n")
        let matchedCrlf = await waitForOutput(session: session, containing: "__WITH_CRLF__", timeout: 3.0)
        XCTAssertTrue(matchedCrlf, "Expected shell to autonomously execute CRLF command, got: \(session.recentOutput(lines: 10))")

        session.terminate()
    }

    private func waitForOutput(session: TerminalSession, containing snippet: String, timeout: TimeInterval) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if session.recentOutput(lines: 10).contains(snippet) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return session.recentOutput(lines: 10).contains(snippet)
    }

    private func bytes(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }

    /// A terminal view hosted in a window that starts out `presence`.
    private func terminalView(in presence: SwitchableTestWindow.Presence) -> (LinkCTerminalView, SwitchableTestWindow) {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        let host = TerminalHostView(frame: view.bounds)
        let window = SwitchableTestWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.presence = presence
        window.contentView = host
        host.show(view)
        return (view, window)
    }

    private func setPresence(_ presence: SwitchableTestWindow.Presence, of window: SwitchableTestWindow) {
        window.presence = presence
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    /// Waits out the display pass a new view queues for itself, so the only dirty range a test sees is
    /// the one its own feed makes. A fixed sleep is not enough: under ThreadSanitizer that pass can run
    /// after it and consume the range the test is about to check.
    private func settleInitialDisplay(of view: LinkCTerminalView) {
        XCTAssertTrue(waitUntil(timeout: 5) { view.getTerminal().getUpdateRange() == nil },
                      "the display pass a new view queues never ran")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }
}
