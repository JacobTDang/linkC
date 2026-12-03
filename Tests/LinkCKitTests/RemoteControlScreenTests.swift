import XCTest
@testable import LinkCKit

/// Remote Control's screens, read the way the once-a-second sweep reads a Claude Code session.
///
/// The fixtures (`Fixtures/claude-remote-control-*.txt`) are constructed from the documented facts, not
/// captured: the docs name the dialog's two options and the footer's `/rc active` and `/rc failed`, but give
/// neither the dialog's wording, nor which option starts highlighted, nor the status panel's layout.
final class RemoteControlScreenTests: XCTestCase {
    private func screen(_ name: String) throws -> [String] { try CodexScreenFixture.rows("claude-remote-control-\(name)") }

    // MARK: - Connected and failed

    func testTheFooterSayingRcActiveReadsConnected() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("connected")), .connected)
    }

    func testTheFooterSayingRcFailedReadsFailedWithTheReasonLine() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("failed")),
                       .failed("Remote Control requires a claude.ai subscription."))
    }

    /// The documented reason texts, each read as the failure it is, whatever glyph leads its row and
    /// whichever apostrophe the CLI draws.
    func testEveryKnownReasonLineIsAFailure() {
        let reasons = [
            "Remote Control requires a claude.ai subscription.",
            "/remote-control requires a claude.ai subscription.",
            "Remote Control requires claude.ai subscription auth.",
            "Remote Control is disabled by your organization's policy",
            "Remote Control is only available when using Claude via api.anthropic.com",
            "Remote Control didn't finish connecting",
            "Remote Control isn't connected.",
        ]
        for reason in reasons {
            for decorated in ["  ⎿  \(reason)", "⏺ \(reason)", reason, "  ⎿  " + reason.replacingOccurrences(of: "'", with: "’")] {
                let rows = ["> /remote-control linkC", decorated, "│ >                │", "  ? for shortcuts"]
                XCTAssertEqual(RemoteControlScreen.read(rows),
                               .failed(decorated.trimmingCharacters(in: CharacterSet(charactersIn: "⎿⏺ "))), decorated)
            }
        }
    }

    /// A narrow terminal hides the footer, so the reason line alone says it failed.
    func testAReasonLineWithNoFooterIsStillAFailure() {
        let rows = ["> /remote-control linkC", "  ⎿  Remote Control isn't connected.", "│ >            │"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .failed("Remote Control isn't connected."))
    }

    /// The footer alone says it failed; its reason may be one the docs do not list.
    func testTheFailedFooterWithNoKnownReasonLineStillFails() {
        let rows = ["> /remote-control linkC", "  ⎿  Something new went wrong.", "│ >            │",
                    "  ? for shortcuts                                            /rc failed"]
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .failed("Remote Control failed: the footer says /rc failed and no reason line is on screen"))
    }

    /// The footer is the current state: an old failure still in the transcript does not outvote it.
    func testAnActiveFooterOutvotesAnOldReasonLine() {
        let rows = ["  ⎿  Remote Control isn't connected.", "> /remote-control linkC", "  ⎿  Remote Control is active.",
                    "│ >            │", "  ? for shortcuts                                            /rc active"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .connected)
    }

    /// An agent discussing the footer in the transcript is not a connected session: only the footer rows count.
    func testRcActiveQuotedInTheTranscriptIsNotConnected() {
        var rows = ["⏺ The footer shows /rc active when Remote Control is connected, and /rc failed when it is not."]
        rows += (0..<10).map { "  ⎿  line \($0)" }
        rows += ["╭─────────────╮", "│ >           │", "╰─────────────╯", "  ⏵⏵ bypass permissions on (shift+tab to cycle)", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    /// A tool result that carries a reason after the session's name is the agent's own report, not the CLI's line.
    func testAReasonQuotedInsideAnotherLineIsNotAFailure() {
        let rows = ["⏺ linkc_remote_control", "  ⎿  linkC · Claude: failed: Remote Control requires a claude.ai subscription.",
                    "│ >            │", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    func testAnOrdinaryIdleScreenReadsNothing() {
        XCTAssertEqual(RemoteControlScreen.read(ScreenFixture.rows(spinnerSeconds: nil)), .nothing)
    }

    func testABlankScreenReadsNothing() {
        XCTAssertEqual(RemoteControlScreen.read([]), .nothing)
    }

    // MARK: - The confirmation dialog

    func testTheDialogWithEnableHighlightedIsRead() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("dialog")),
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0, optionCount: 2)))
    }

    func testTheDialogWithNeverMindHighlightedIsRead() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("dialog-never-mind-highlighted")),
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 1, optionCount: 2)))
    }

    /// A dialog that does not number its options is answered with the arrow keys, so which row carries
    /// the pointer is all there is to read.
    func testADialogWithNoNumbersIsRead() {
        let rows = ["  Enable Remote Control?", "  ❯ Enable Remote Control", "    Never mind", "  Enter to confirm"]
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: 0, optionCount: 2)))
        let other = ["  Enable Remote Control?", "    Enable Remote Control", "  ❯ Never mind", "  Enter to confirm"]
        XCTAssertEqual(RemoteControlScreen.read(other),
                       .dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: 1, optionCount: 2)))
    }

    /// With no pointer on either row nothing says which option is highlighted. The reading says so, rather than guess.
    func testADialogWithNoPointerHasNoHighlight() {
        let rows = ["  Enable Remote Control?", "  1. Enable Remote Control", "  2. Never mind", "  Enter to confirm"]
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: nil, optionCount: 2)))
    }

    /// The same two rows printed in the conversation, above a live input box, are not a dialog.
    func testTheDialogsTextAboveAnInputBoxIsNotADialog() {
        let rows = ["⏺ The first run asks:", "  ❯ 1. Enable Remote Control", "    2. Never mind",
                    "╭─────────────╮", "│ ❯           │", "╰─────────────╯", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    /// A dialog answered long ago has scrolled up; whatever is drawn under it now is not the dialog.
    func testAnAnsweredDialogFurtherUpTheScreenIsNotADialog() {
        var rows = ["  ❯ 1. Enable Remote Control", "    2. Never mind"]
        rows += (0..<8).map { "  ⎿  output line \($0)" }
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    func testOneOptionAloneIsNotADialog() {
        XCTAssertEqual(RemoteControlScreen.read(["  ❯ 1. Enable Remote Control", "  Enter to confirm"]), .nothing)
    }

    // MARK: - The status panel

    func testTheStatusPanelOfAConnectedSessionIsRead() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("status-panel")), .statusPanel)
    }

    /// The panel and the dialog are told apart: each only reads as itself.
    func testTheDialogIsNotAStatusPanelAndTheReverse() throws {
        XCTAssertNotEqual(RemoteControlScreen.read(try screen("dialog")), .statusPanel)
        XCTAssertNotEqual(RemoteControlScreen.read(try screen("status-panel")),
                          .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0, optionCount: 2)))
    }

    func testTheWordsDisconnectAndRemoteControlInTheTranscriptAreNotAStatusPanel() {
        let rows = ["⏺ Disconnect from Remote Control with the panel's first option.",
                    "╭─────────────╮", "│ ❯           │", "╰─────────────╯", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    // MARK: - Every other agent's fixture

    func testNoOtherFixtureReadsAsRemoteControl() throws {
        let others = CodexScreenFixture.allNames().filter { !$0.hasPrefix("claude-remote-control-") }
        XCTAssertFalse(others.isEmpty)
        for name in others {
            XCTAssertEqual(RemoteControlScreen.read(try CodexScreenFixture.rows(name)), .nothing, name)
        }
    }
}
