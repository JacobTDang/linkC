import XCTest
@testable import LinkCKit

/// Remote Control's screens, read the way the once-a-second sweep reads a Claude Code session.
///
/// The fixtures (`Fixtures/claude-remote-control-*.txt`) are drawn from the texts and layout code in the
/// agent CLI's own binary (v2.1.335), not captured from a live terminal: the footer pill, the transcript line
/// that says it connected, the first-run dialog and the panel `/remote-control` opens on a connected session.
final class RemoteControlScreenTests: XCTestCase {
    private func screen(_ name: String) throws -> [String] { try CodexScreenFixture.rows("claude-remote-control-\(name)") }

    /// An idle session's input box and a footer line, with `pill` at the footer's right edge.
    private func idleScreen(above: [String] = [], pill: String?) -> [String] {
        var footer = "  ⏵⏵ bypass permissions on (shift+tab to cycle)"
        if let pill { footer += String(repeating: " ", count: 40) + pill }
        return above + ["╭─────────────────────────────╮", "│ >                           │", "╰─────────────────────────────╯", footer]
    }

    private let activeLine = "/remote-control is active · Continue here, on your phone, or at https://claude.ai/code/session_01Example"
    private let genericFailure = "Remote Control failed: the footer says /rc failed and no reason line is on screen"

    // MARK: - The footer pill

    func testTheFooterPillsEveryStateIsRead() {
        let cases: [(pill: String, reading: RemoteControlScreen.Reading)] = [
            ("/rc active", .connected),
            ("/rc connecting…", .connecting),
            ("/rc reconnecting", .connecting),
            ("/rc failed", .failed(genericFailure)),
            ("rc failed", .failed(genericFailure)),
            ("rc reconnecting", .connecting),
            ("rc connecting…", .connecting),
        ]
        for (pill, reading) in cases {
            XCTAssertEqual(RemoteControlScreen.read(idleScreen(pill: pill)), reading, pill)
        }
    }

    /// After the badge has been shown five times the active pill is only `/rc`, so a bare `/rc` at the footer's
    /// right edge is the connected pill.
    func testABareRcPillAtTheFootersRightEdgeReadsConnected() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("connected-bare-pill")), .connected)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(pill: "/rc")), .connected)
    }

    /// A compact `rc` is drawn for every state on a color terminal and differs only in color, so it says nothing.
    func testACompactRcAloneSaysNothing() {
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(pill: "rc")), .nothing)
    }

    /// `/rc` anywhere but a footer's right edge is text: a command mentioned in the conversation, or a path.
    func testABareRcThatIsNotThePillIsNotConnected() {
        let mentioned = idleScreen(above: ["⏺ Type /rc to see it"], pill: nil)
        XCTAssertEqual(RemoteControlScreen.read(mentioned), .nothing)
        let inTheFooterText = ["│ >                           │", "  Try /rc status for more", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(inTheFooterText), .nothing)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(pill: "see /rc")), .nothing, "one space before it is not the footer's gap")
        XCTAssertEqual(RemoteControlScreen.read(["⏺ the footer shows /rc"]), .nothing, "the conversation's own sentence")
    }

    /// An agent explaining the footer ends a sentence with the pill's words, one space after the rest of it.
    func testAPillsWordsClosingASentenceAboveTheInputBoxAreNotThePill() {
        for sentence in ["⏺ The footer then shows /rc active", "⏺ If it fails it shows /rc failed", "⏺ The compact form is rc failed"] {
            XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: [sentence], pill: nil)), .nothing, sentence)
        }
    }

    func testAPillQuotedFarAboveTheFooterIsNotRead() {
        var rows = ["⏺ The footer shows /rc active when Remote Control is connected, and /rc failed when it is not."]
        rows += (0..<10).map { "  ⎿  line \($0)" }
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: rows, pill: nil)), .nothing)
    }

    func testTheConnectingFixtureReadsConnecting() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("connecting")), .connecting)
    }

    /// The pill is the current state: an old failure still in the transcript does not outvote it.
    func testTheFootersStateOutvotesAnOldReasonLine() {
        let old = ["  ⎿  Remote Control isn't connected.", "> /remote-control linkC", ""]
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: old, pill: "/rc active")), .connected)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: old, pill: "/rc connecting…")), .connecting)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: old, pill: "/rc reconnecting")), .connecting)
    }

    // MARK: - The transcript line

    func testTheTranscriptLineSayingItIsActiveReadsConnected() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("connected")), .connected)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: ["  " + activeLine], pill: nil)), .connected,
                       "with the footer hidden or a bare rc, the line is still enough")
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: ["  " + activeLine], pill: "rc")), .connected)
    }

    /// The line is the CLI's own: an agent quoting it, a tool result carrying it and the command's echo all lead with a glyph.
    func testTheLineQuotedInTheConversationIsNotConnected() {
        for quoted in ["⏺ It prints \(activeLine)", "  ⎿  \(activeLine)", "> \(activeLine)", "⏺ \(activeLine)"] {
            XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: [quoted], pill: nil)), .nothing, quoted)
        }
    }

    /// The line is the transcript's record of an earlier connection; the footer is the state now. The line speaks
    /// only when no pill is visible.
    func testAVisibleFooterPillOutvotesTheTranscriptLine() {
        let line = ["  " + activeLine]
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: line, pill: "/rc failed")), .failed(genericFailure))
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: line, pill: "/rc reconnecting")), .connecting)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: line, pill: "/rc active")), .connected)
        XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: line, pill: nil)), .connected)
    }

    // MARK: - Failures

    func testTheFooterSayingRcFailedReadsFailedWithTheReasonLine() throws {
        XCTAssertEqual(
            RemoteControlScreen.read(try screen("failed")),
            .failed("Remote Control requires a claude.ai subscription. Run `claude auth login` to sign in with your claude.ai account."))
    }

    /// Each reason text the binary carries, read as the failure it is, whatever glyph leads its row and
    /// whichever apostrophe the CLI draws.
    func testEveryKnownReasonLineIsAFailure() {
        let reasons = [
            "Remote Control requires a claude.ai subscription. Run `claude auth login` to sign in with your claude.ai account.",
            "Remote Control requires claude.ai subscription auth.",
            "Remote Control is disabled by your organization's policy. Contact your organization admin for access.",
            "Remote Control is only available when using Claude via api.anthropic.com.",
            "Remote Control is only available with claude.ai subscriptions. Please use `/login` to sign in with your claude.ai account.",
            "Remote Control is not available inside a cloud session.",
            "Remote Control needs a claude.ai sign-in.",
            "Remote Control stopped: the server refused to reconnect this computer.",
            "Remote Control could not renew this computer's connection: expired",
            "Remote Control was turned off by your organization's policy.",
            "Remote Control server rejected the request (HTTP 403) — run /remote-control to retry",
            "Remote Control disconnected.",
            "Remote Control isn't connected.",
            "Remote Control not started here · another Claude Code on this machine already has Remote Control for this conversation · run /remote-control to move it to this terminal",
            "disabled after repeated failures · restart to retry",
            "Run /remote-control to retry",
            "Not connected",
        ]
        for reason in reasons {
            for decorated in ["  ⎿  \(reason)", "⏺ \(reason)", reason, "  ⎿  " + reason.replacingOccurrences(of: "'", with: "’")] {
                let rows = ["> /remote-control linkC", decorated, "│ >                │", "  ? for shortcuts"]
                XCTAssertEqual(RemoteControlScreen.read(rows),
                               .failed(decorated.trimmingCharacters(in: CharacterSet(charactersIn: "⎿⏺ "))), decorated)
            }
        }
    }

    /// The error the panel and the footer's detail line carry, after a label of its own.
    func testTheRepeatedFailuresTextIsAFailureWhereverItsRowOpens() {
        let rows = ["> /remote-control linkC", "  ⎿  Remote Control: disabled after repeated failures · restart to retry", "│ >   │", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .failed("Remote Control: disabled after repeated failures · restart to retry"))
    }

    /// `Not connected` is also what the MCP client says for any server, so only a row that is just that counts.
    func testNotConnectedInsideAnotherSentenceIsNotAFailure() {
        for row in ["  ⎿  Error: Not connected", "Not connected to Cloud gateway", "⏺ Not connected is what it said"] {
            XCTAssertEqual(RemoteControlScreen.read(["> hi", row, "│ >   │", "  ? for shortcuts"]), .nothing, row)
        }
    }

    /// A narrow terminal hides the footer, so the reason line alone says it failed.
    func testAReasonLineWithNoFooterIsStillAFailure() {
        let rows = ["> /remote-control linkC", "  ⎿  Remote Control isn't connected.", "│ >            │"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .failed("Remote Control isn't connected."))
    }

    /// The footer alone says it failed; its reason may be one the binary does not list.
    func testTheFailedFooterWithNoKnownReasonLineStillFails() {
        let rows = idleScreen(above: ["> /remote-control linkC", "  ⎿  Something new went wrong."], pill: "/rc failed")
        XCTAssertEqual(RemoteControlScreen.read(rows), .failed(genericFailure))
    }

    /// A tool result that carries a reason after the session's name is the agent's own report, not the CLI's line.
    func testAReasonQuotedInsideAnotherLineIsNotAFailure() {
        let rows = ["⏺ linkc_remote_control", "  ⎿  linkC · Claude: failed: Remote Control requires a claude.ai subscription.",
                    "│ >            │", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    /// A row the user's own message echoes (`> ...`, or the composer's own `❯ ...`) is the user's words, not the
    /// CLI's: quoting a reason text there is not a failure.
    func testTheUsersOwnEchoOfAReasonIsNotAReason() {
        let echoes = ["> Remote Control requires a claude.ai subscription", "❯ Remote Control isn't connected.",
                      "> /remote-control linkC · Remote Control stopped"]
        for echo in echoes {
            XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: [echo], pill: nil)), .nothing, echo)
            XCTAssertEqual(RemoteControlScreen.read(idleScreen(above: [echo], pill: "/rc failed")), .failed(genericFailure), echo)
        }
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
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0)))
    }

    func testTheDialogWithNeverMindHighlightedIsRead() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("dialog-never-mind-highlighted")),
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 1)))
    }

    /// For a moment after it opens the options are disabled and neither wears the pointer, but the numbers show.
    func testTheDialogBeforeItsOptionsAreLiveHasNoHighlight() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("dialog-no-pointer")),
                       .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: nil)))
    }

    /// A narrow terminal wraps each description onto the rows under its option, then the hint comes.
    func testTheDialogWithWrappedDescriptionsIsRead() {
        let rows = [
            "Remote Control",
            "Take this session with you and pick up right where you left off on any",
            "device. Open the Code tab in the Claude mobile app, or visit claude.ai/code",
            "in a browser.",
            "❯ 1. Enable Remote Control  Opens a secure connection to",
            "                            claude.ai.",
            "  2. Never mind             You can always enable it later with",
            "                            /remote-control.",
            "  Enter to confirm · Esc to cancel",
        ]
        XCTAssertEqual(RemoteControlScreen.read(rows), .dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0)))
    }

    /// A dialog that does not number its options is answered with the arrow keys, so which row carries
    /// the pointer is all there is to read.
    func testADialogWithNoNumbersIsRead() {
        let rows = ["  Remote Control", "  ❯ Enable Remote Control", "    Never mind", "  Enter to confirm"]
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: 0)))
        let other = ["  Remote Control", "    Enable Remote Control", "  ❯ Never mind", "  Enter to confirm"]
        XCTAssertEqual(RemoteControlScreen.read(other),
                       .dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: 1)))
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

    /// The same lines quoted above the user's own draft: the draft's row is the composer, so what is above it
    /// is the conversation and not a dialog.
    func testTheDialogsTextAboveADraftIsNotADialog() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("dialog-quoted-above-draft")), .nothing)
        for draft in ["│ > what does it do │", "│ ❯ what does it do │", "│ >  │"] {
            let rows = ["⏺ The first run asks:", "  ❯ 1. Enable Remote Control", "    2. Never mind",
                        "╭─────────────╮", draft, "╰─────────────╯", "  ? for shortcuts"]
            XCTAssertEqual(RemoteControlScreen.read(rows), .nothing, draft)
        }
    }

    func testThePanelsTextAboveADraftIsNotThePanel() {
        let rows = ["  Remote Control", "    Disconnect this session", "  ❯ Continue",
                    "╭─────────────╮", "│ > a draft   │", "╰─────────────╯", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    // MARK: - What the bottom of the screen offers

    private func input(_ fixture: String) throws -> RemoteControlScreen.Input {
        RemoteControlScreen.input(in: try screen(fixture))
    }

    func testAnEmptyComposerIsEmpty() throws {
        XCTAssertEqual(try input("composer-empty"), .empty)
        XCTAssertEqual(try input("connected"), .empty)
        XCTAssertEqual(try input("connecting"), .empty)
        XCTAssertEqual(RemoteControlScreen.input(in: ScreenFixture.rows(spinnerSeconds: nil)), .empty)
    }

    /// The rows alone cannot tell a draft from the dimmed example an empty box shows: both are text.
    func testAComposerHoldingTextIsText() throws {
        XCTAssertEqual(try input("draft"), .text)
        XCTAssertEqual(try input("placeholder"), .text)
        XCTAssertEqual(RemoteControlScreen.input(in: idleScreen(pill: "/rc active").map { $0.replacingOccurrences(of: "│ >  ", with: "│ > hi") }), .text)
    }

    func testAMultiLineDraftIsText() {
        let rows = ["╭────────────╮", "│ > first    │", "│   second   │", "╰────────────╯", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .text)
    }

    /// The input box with only a rule above and below it, and no side bars.
    func testAComposerDrawnBetweenTwoRulesIsRead() {
        XCTAssertEqual(RemoteControlScreen.input(in: ["────────────", "❯", "────────────", "  ? for shortcuts"]), .empty)
        XCTAssertEqual(RemoteControlScreen.input(in: ["────────────", "❯ a draft", "────────────", "  ? for shortcuts"]), .text)
    }

    /// A named session's box carries the name in its top border (Claude Code 2.1.354).
    func testAComposerWithTheSessionsNameInItsBorderIsRead() {
        let box = { (prompt: String) in ["───────── release-work ─", prompt, "────────────────────────", "  ? for shortcuts"] }
        XCTAssertEqual(RemoteControlScreen.input(in: box("❯")), .empty)
        XCTAssertEqual(RemoteControlScreen.input(in: box("❯ a draft")), .text)
        XCTAssertEqual(RemoteControlScreen.input(in: box("❯ Press up to edit queued messages")), .empty)
    }

    /// Claude Code 2.1.354 asks some questions under the composer, which stays on screen: a Return answers them.
    func testAQuestionUnderTheComposerIsAMenu() {
        let rows = ["────────────", "❯", "────────────", "  ? for shortcuts", "────────────", "  Teach auto mode?", "  ❯ 1. Yes", "    2. Not now"]
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .menu)
    }

    /// A few rows of footer sit under the box: hints, a notice, the pill.
    func testTheFooterRowsUnderTheComposerDoNotHideIt() {
        let rows = ["╭────────────╮", "│ >          │", "╰────────────╯",
                    "  ⚠ 5 MCP servers need authentication", "  ⏵⏵ bypass permissions on        /rc active", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .empty)
    }

    /// Option rows in the conversation above a composer are output, not an open menu.
    func testANumberedListAboveTheComposerIsNotAMenu() {
        let rows = ["⏺ Three options:", "  1. one", "  2. two", "  ❯ 3. three"] + idleScreen(pill: nil)
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .empty)
    }

    // MARK: - Drafts, from what is drawn dim

    /// The empty box's example is drawn dim and a draft is not: with the plain rows to go by, a composer whose only
    /// text is dim is empty, and one with plain text is a draft.
    func testAComposerWhoseOnlyTextIsDimIsEmpty() throws {
        let rows = try screen("placeholder")
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .text, "the rows alone cannot tell")
        let plain = rows.map { $0.replacingOccurrences(of: "Try \"fix lint errors\"", with: String(repeating: " ", count: 21)) }
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { plain }), .empty)
    }

    func testAComposerWithPlainTextIsADraft() throws {
        let rows = try screen("draft")
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { rows }), .text)
        let dimTail = rows.map { $0.replacingOccurrences(of: "and then", with: "        ") }
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { dimTail }), .text, "the plain part is still a draft")
    }

    /// With a composer on screen the plain rows decide whether it holds text, whatever the rows show: the rows read
    /// a character they cannot draw as a blank. A screen with no composer never asks.
    func testThePlainRowsAreAskedForWheneverAComposerIsOnScreen() throws {
        var asked = 0
        func plain(_ rows: [String]) -> () -> [String] { { asked += 1; return rows } }
        let empty = try screen("composer-empty")
        XCTAssertEqual(RemoteControlScreen.input(in: empty, plainRows: plain(empty)), .empty)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(RemoteControlScreen.input(in: try screen("model-picker"), plainRows: plain([])), .menu)
        XCTAssertEqual(asked, 1, "no composer, nothing to ask")
        var drafted = empty
        drafted[drafted.lastIndex { $0.hasPrefix("│ >") }!] = "│ > 🙂" + String(repeating: " ", count: 80) + "│"
        let plainDraft = drafted
        XCTAssertEqual(RemoteControlScreen.input(in: empty, plainRows: { plainDraft }), .text, "the plain rows hold text the rows cannot show")
    }

    /// The plain rows must line up with the rows, one for one: when they do not, the text is taken for a draft and
    /// the command waits, whatever the plain rows say.
    func testPlainRowsThatDoNotLineUpWithTheRowsLeaveTheTextADraft() throws {
        let rows = try screen("placeholder")
        let blanked = rows.map { $0.replacingOccurrences(of: "Try \"fix lint errors\"", with: String(repeating: " ", count: 21)) }
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { blanked }), .empty)
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { Array(blanked.dropLast()) }), .text, "one row short")
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { blanked + ["extra"] }), .text, "one row over")
        XCTAssertEqual(RemoteControlScreen.input(in: rows, plainRows: { [] }), .text, "none")
        let empty = try screen("composer-empty")
        XCTAssertEqual(RemoteControlScreen.input(in: empty, plainRows: { Array(empty.dropLast()) }), .text, "an empty box, but unread")
    }

    /// The box grows with a long draft: the bottom-most box that opens with the prompt is the composer, however
    /// tall, and an empty box left higher up is not.
    func testADraftTallerThanTenRowsIsTheComposer() {
        let rule = String(repeating: "─", count: 30)
        let older = ["╭\(rule)╮", "│ >                            │", "╰\(rule)╯"]
        let box = ["╭\(rule)╮", "│ > line 1"] + (2...14).map { "│ line \($0)" } + ["╰\(rule)╯"]
        XCTAssertEqual(RemoteControlScreen.input(in: older + box + ["  ? for shortcuts"]), .text)
        XCTAssertEqual(RemoteControlScreen.input(in: box + ["  ? for shortcuts"]), .text)
    }

    /// The pill is on the footer line, which a tall status line pushes down from the box: it is looked for in every
    /// row under the composer, not only the last few.
    func testThePillSixRowsBelowTheBoxIsRead() {
        let box = ["╭──────────────╮", "│ >            │", "╰──────────────╯"]
        let status = (1...5).map { "  status row \($0)" }
        let footer = "  ? for shortcuts" + String(repeating: " ", count: 40) + "/rc"
        let rows = ["⏺ Done."] + box + status + [footer, "  ⏵⏵ bypass permissions on (shift+tab to cycle)", "  a hint", "  another hint"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .connected)
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .empty)
    }

    /// A pill's words above the box belong to the conversation.
    func testPillWordsAboveTheBoxAreNotAPill() {
        let box = ["╭──────────────╮", "│ >            │", "╰──────────────╯"]
        let rows = ["⏺ It shows  /rc active"] + box + ["  status", "  more", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    /// A status line under the box, six rows tall, then the permissions-mode line and the footer: the composer
    /// is found by its box, wherever in the bottom of the screen it sits.
    func testATallStatusLineUnderTheComposerDoesNotHideIt() throws {
        XCTAssertEqual(try input("tall-status"), .empty)
        XCTAssertEqual(RemoteControlScreen.read(try screen("tall-status")), .connected, "the bare pill is on the last row")
    }

    func testAComposerHighUpTheScreenIsStillFoundWhenTheStatusRowsAreMany() {
        let status = (0..<12).map { "  status row \($0)" }
        XCTAssertEqual(RemoteControlScreen.input(in: ["╭────────────╮", "│ > a draft  │", "╰────────────╯"] + status), .text)
    }

    /// A rule above the status rows, or any other rule, is not the composer: its box has no prompt in it.
    func testRulesAroundOtherRowsAreNotTheComposer() {
        let rows = ["────────────", "❯", "────────────", "  main · linkC", "────────────", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .empty)
        XCTAssertEqual(RemoteControlScreen.input(in: ["────────────", "  Help", "  /status shows it", "────────────", "  ? for shortcuts"]), .unrecognized)
    }

    /// Bash mode draws `!` where the prompt pointer was: no composer to type a slash command into.
    func testBashModeIsNotAComposer() {
        let rows = ["╭────────────╮", "│ ! ls       │", "╰────────────╯", "  ! for bash mode"]
        XCTAssertEqual(RemoteControlScreen.input(in: rows), .unrecognized)
    }

    /// The composer is the box with the prompt pointer in it, and its row is never read as an option: a draft that
    /// opens with a number is a draft, not a menu.
    func testADraftThatOpensLikeAnOptionIsStillADraft() {
        for draft in ["│ > 1. fix the thing │", "│ ❯ 2) the second │", "│ > 3. │"] {
            let rows = ["╭─────────────╮", draft, "╰─────────────╯", "  ? for shortcuts"]
            XCTAssertEqual(RemoteControlScreen.input(in: rows), .text, draft)
        }
    }

    /// Dialog-shaped lines above such a draft are the conversation, not a live dialog or panel.
    func testDialogLinesAboveADraftThatOpensLikeAnOptionAreNotLive() {
        for draft in ["│ > 1. what does it do │", "│ ❯ 2) and this │"] {
            let dialog = ["⏺ The first run asks:", "  ❯ 1. Enable Remote Control", "    2. Never mind",
                          "╭─────────────╮", draft, "╰─────────────╯", "  ? for shortcuts"]
            XCTAssertEqual(RemoteControlScreen.read(dialog), .nothing, draft)
            let panel = ["  Remote Control", "    Disconnect this session", "  ❯ Continue",
                         "╭─────────────╮", draft, "╰─────────────╯", "  ? for shortcuts"]
            XCTAssertEqual(RemoteControlScreen.read(panel), .nothing, draft)
        }
    }

    /// Another picker or dialog stands where the composer was: its option rows are all there is.
    func testAPickerOrDialogInPlaceOfTheComposerIsAMenu() throws {
        XCTAssertEqual(try input("model-picker"), .menu)
        XCTAssertEqual(try input("resume-picker"), .menu)
        XCTAssertEqual(try input("dialog"), .menu)
        XCTAssertEqual(try input("dialog-no-pointer"), .menu)
        XCTAssertEqual(try input("status-panel"), .menu)
    }

    /// Nothing says what the bottom is: a banner, or a blank screen.
    func testAScreenWithNeitherAComposerNorOptionsIsUnrecognized() {
        XCTAssertEqual(RemoteControlScreen.input(in: []), .unrecognized)
        XCTAssertEqual(RemoteControlScreen.input(in: [" ▐▛███▜▌   Claude Code v2.1.335", "▝▜█████▛▘  ~/Projects/linkC"]), .unrecognized)
    }

    // MARK: - The panel a connected session opens

    func testThePanelOfAConnectedSessionIsReadWithContinueHighlighted() throws {
        XCTAssertEqual(RemoteControlScreen.read(try screen("status-panel")),
                       .statusPanel(.init(highlightedIndex: 2, continueIndex: 2, failure: nil)))
    }

    private func panel(highlighted: Int?, items: [String] = ["Disconnect this session", "Show QR code", "Continue"],
                       body: [String] = ["Remote Control", "This session is available in the Claude mobile app and at claude.ai/code."]) -> [String] {
        let rows = items.enumerated().map { "\($0.offset == highlighted ? "❯" : " ") \($0.element)" }
        return body + rows + ["  Esc to close"]
    }

    func testThePanelsPointerOnDisconnectIsRead() {
        XCTAssertEqual(RemoteControlScreen.read(panel(highlighted: 0)),
                       .statusPanel(.init(highlightedIndex: 0, continueIndex: 2, failure: nil)))
    }

    func testThePanelWithNoQrItemHasContinueSecond() {
        let rows = panel(highlighted: 1, items: ["Disconnect this session", "Continue"])
        XCTAssertEqual(RemoteControlScreen.read(rows), .statusPanel(.init(highlightedIndex: 1, continueIndex: 1, failure: nil)))
    }

    func testThePanelWithTheQrCodeShownOrUnavailableIsRead() {
        for qr in ["Hide QR code", "QR code unavailable"] {
            let rows = panel(highlighted: 2, items: ["Disconnect this session", qr, "Continue"])
            XCTAssertEqual(RemoteControlScreen.read(rows), .statusPanel(.init(highlightedIndex: 2, continueIndex: 2, failure: nil)), qr)
        }
    }

    /// The facts on the Disconnect row (the QR hint, or that it archives) share its row.
    func testTheItemsFactsOnTheSameRowAreIgnored() {
        let rows = panel(highlighted: 0, items: [
            "Disconnect this session   Can archive it now and stop a later --resume reconnecting it",
            "Show QR code              Scan with your phone to open this session", "Continue"])
        XCTAssertEqual(RemoteControlScreen.read(rows), .statusPanel(.init(highlightedIndex: 0, continueIndex: 2, failure: nil)))
    }

    func testThePanelWithNoPointerHasNoHighlight() {
        XCTAssertEqual(RemoteControlScreen.read(panel(highlighted: nil)),
                       .statusPanel(.init(highlightedIndex: nil, continueIndex: 2, failure: nil)))
    }

    /// Opened on a session that is not actually connected, the panel's body says so, with the error under it.
    func testThePanelOfASessionThatIsNotConnectedCarriesItsFailure() {
        let rows = panel(highlighted: 2, body: ["Remote Control", "⚠ Remote Control isn't connected.", "disabled after repeated failures · restart to retry"])
        XCTAssertEqual(RemoteControlScreen.read(rows),
                       .statusPanel(.init(highlightedIndex: 2, continueIndex: 2, failure: "disabled after repeated failures · restart to retry")))
    }

    func testThePanelAndTheDialogAreToldApart() throws {
        XCTAssertNotEqual(RemoteControlScreen.read(try screen("dialog")), RemoteControlScreen.read(try screen("status-panel")))
        if case .dialog = RemoteControlScreen.read(try screen("status-panel")) { XCTFail("the panel is not the dialog") }
        if case .statusPanel = RemoteControlScreen.read(try screen("dialog")) { XCTFail("the dialog is not the panel") }
    }

    /// The panel's two items printed in the conversation, above a live input box, are not the panel.
    func testThePanelsTextAboveAnInputBoxIsNotThePanel() {
        let rows = ["⏺ The panel offers:", "  ❯ Disconnect this session", "    Continue",
                    "╭─────────────╮", "│ >           │", "╰─────────────╯", "  ? for shortcuts"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    /// Continue is the next item or the one after; a row of that name further down is something else.
    func testAContinueRowFurtherDownIsNotThePanelsItem() {
        let rows = ["  ❯ Disconnect this session", "    a row", "    another row", "    a third row", "  ❯ Continue"]
        XCTAssertEqual(RemoteControlScreen.read(rows), .nothing)
    }

    func testTheWordsDisconnectAndContinueAloneAreNotThePanel() {
        let rows = ["⏺ Disconnect this session, then Continue with the next step.",
                    "╭─────────────╮", "│ >           │", "╰─────────────╯", "  ? for shortcuts"]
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
