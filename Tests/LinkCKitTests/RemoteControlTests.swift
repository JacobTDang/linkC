import XCTest
@testable import LinkCKit

/// What linkC decides about Remote Control without a terminal: the name each session gets, the keys that
/// answer the dialog, the sessions it turns on, one session's run from typing the command to its result, and
/// the lines the tool returns.
final class RemoteControlTests: XCTestCase {
    // MARK: - Names

    func testASessionIsNamedByItsProjectAndTitle() {
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC", title: "Fix the relay"), "linkC · Fix the relay")
    }

    func testABlankOrMissingTitleLeavesTheProjectName() {
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC", title: nil), "linkC")
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC", title: ""), "linkC")
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC", title: " \n\t "), "linkC")
    }

    /// The name is typed on one line after `/remote-control`: a title that spans lines or pads itself is trimmed to one.
    func testTheTitleIsTrimmedAndKeptOnOneLine() {
        XCTAssertEqual(RemoteControl.name(cwd: "/p/linkC", title: "  Fix the\nrelay\t now  "), "linkC · Fix the relay now")
    }

    /// The name is pasted into a session's composer: an escape, DEL or a C1 control in a title or a folder name
    /// could end the paste early and run as keys, so none of them is typed. Line breaks still separate words.
    func testControlCharactersAreNotTyped() {
        let escape = "\u{1b}[201~"
        XCTAssertEqual(RemoteControl.name(cwd: "/p/linkC", title: "a\(escape)b"), "linkC · a[201~b")
        XCTAssertEqual(RemoteControl.name(cwd: "/p/linkC", title: "x\u{7f}y\u{9b}z\u{0}w\u{7}"), "linkC · xyzw")
        XCTAssertEqual(RemoteControl.name(cwd: "/p/linkC", title: "one\r\ntwo\u{85}three"), "linkC · one two three")
        XCTAssertEqual(RemoteControl.name(cwd: "/p/a\(escape)b", title: nil), "a[201~b")
        XCTAssertEqual(RemoteControl.name(cwd: "/p/lin\nkC", title: "t"), "lin kC · t")
        XCTAssertEqual(RemoteControl.name(cwd: "/p/linkC", title: "\u{1b}\u{7f}"), "linkC")
    }

    func testTheProjectIsTheFoldersLastComponent() {
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC/", title: "x"), "linkC · x")
        XCTAssertEqual(RemoteControl.name(cwd: "/", title: nil), "/")
    }

    func testTheCommandIsTheSlashCommandWithTheName() {
        XCTAssertEqual(RemoteControl.command(named: "linkC · Claude"), "/remote-control linkC · Claude")
    }

    // MARK: - Keys

    private func dialog(enable: Int = 0, number: Int? = 1, highlighted: Int?) -> RemoteControlScreen.Dialog {
        .init(enableIndex: enable, enableNumber: number, highlightedIndex: highlighted)
    }

    func testEnterAnswersADialogWhoseEnableOptionIsHighlighted() {
        XCTAssertEqual(dialog(highlighted: 0).keysToEnable, [.enter])
        XCTAssertEqual(dialog(number: nil, highlighted: 0).keysToEnable, [.enter])
    }

    /// Enter on a highlighted Never mind would turn it down: the number selects Enable instead.
    func testTheNumberAnswersANumberedDialogWhoseOtherOptionIsHighlighted() {
        XCTAssertEqual(dialog(highlighted: 1).keysToEnable, [.number(1)])
        XCTAssertEqual(dialog(enable: 1, number: 2, highlighted: 0).keysToEnable, [.number(2)])
    }

    /// Arrows and Enter in one burst would press Enter on whatever the arrows did not reach: with no digit to
    /// select the option, no key is chosen.
    func testNoKeysAreChosenForADialogWithNoNumbersWhoseOtherOptionIsHighlighted() {
        XCTAssertNil(dialog(number: nil, highlighted: 1).keysToEnable)
        XCTAssertNil(dialog(enable: 1, number: nil, highlighted: 0).keysToEnable)
        XCTAssertNil(dialog(enable: 2, number: nil, highlighted: 0).keysToEnable)
    }

    /// Nothing says where the pointer is, so no key is chosen: pressing Enter might turn Remote Control down.
    func testNoKeysAreChosenWhenTheHighlightIsUnknownAndTheOptionsHaveNoNumbers() {
        XCTAssertNil(dialog(number: nil, highlighted: nil).keysToEnable)
    }

    func testANumberedDialogIsAnsweredByNumberEvenWhenTheHighlightIsUnknown() {
        XCTAssertEqual(dialog(highlighted: nil).keysToEnable, [.number(1)])
    }

    // MARK: - Keys out of the panel

    private func panel(highlighted: Int?, continueAt: Int = 2, failure: String? = nil) -> RemoteControlScreen.StatusPanel {
        .init(highlightedIndex: highlighted, continueIndex: continueAt, failure: failure)
    }

    /// Enter is pressed only with the pointer on Continue.
    func testEnterLeavesThePanelOnlyFromContinue() {
        XCTAssertEqual(panel(highlighted: 2).keysToContinue, [.enter])
        XCTAssertEqual(panel(highlighted: 1, continueAt: 1).keysToContinue, [.enter])
    }

    /// From any other item the pointer is moved down to Continue and the screen read again before Enter.
    func testTheOtherItemsMoveDownToContinueWithoutEnter() {
        XCTAssertEqual(panel(highlighted: 0).keysToContinue, [.down, .down])
        XCTAssertEqual(panel(highlighted: 1).keysToContinue, [.down])
        XCTAssertEqual(panel(highlighted: 0, continueAt: 1).keysToContinue, [.down])
    }

    func testNoKeysAreChosenWhenThePointerIsNotShown() {
        XCTAssertNil(panel(highlighted: nil).keysToContinue)
    }

    /// Disconnect is the first item, so no plan from it may contain Enter.
    func testNoPlanFromAnItemBeforeContinueContainsEnter() {
        for continueAt in 1...2 {
            for highlighted in 0..<continueAt {
                XCTAssertFalse(panel(highlighted: highlighted, continueAt: continueAt).keysToContinue?.contains(.enter) ?? false,
                               "\(highlighted) of \(continueAt)")
            }
        }
    }

    func testEachKeyIsWhatTheTerminalSends() {
        XCTAssertEqual(RemoteControlKey.enter.sequence, "\r")
        XCTAssertEqual(RemoteControlKey.escape.sequence, "\u{1b}")
        XCTAssertEqual(RemoteControlKey.down.sequence, "\u{1b}[B")
        XCTAssertEqual(RemoteControlKey.number(2).sequence, "2")
    }

    // MARK: - Targets

    private func session(_ id: String, _ agent: AgentKind, _ state: SessionState = .ready, worker: Bool = false) -> Session {
        Session(id: id, cwd: "/p/\(id)", title: id, state: state, agentKind: agent, isWorker: worker)
    }

    func testOnlyRunningClaudeSessionsAreTargeted() {
        let sessions = [
            session("a", .claude), session("b", .codex), session("c", .claude, .ended), session("d", .shell),
            session("e", .claude, .working), session("f", .claude, .waitingPermission, worker: true),
            session("g", .claude, .starting), session("h", .cursor),
        ]
        XCTAssertEqual(RemoteControl.targets(among: sessions).map(\.id), ["a", "e", "f", "g"])
    }

    func testNoSessionsAreNoTargets() {
        XCTAssertEqual(RemoteControl.targets(among: []), [])
    }

    // MARK: - The report

    func testEveryOutcomeHasItsLine() {
        XCTAssertEqual(RemoteControlOutcome.connected.text, "connected")
        XCTAssertEqual(RemoteControlOutcome.alreadyConnected.text, "already connected")
        XCTAssertEqual(RemoteControlOutcome.failed("Remote Control isn't connected.").text,
                       "failed: Remote Control isn't connected.")
        XCTAssertEqual(RemoteControlOutcome.inProgress.text,
                       "still in progress; linkC keeps working on it and tells you if it fails")
    }

    func testOnlyAFailureIsAFailure() {
        XCTAssertTrue(RemoteControlOutcome.failed("x").isFailure)
        for outcome in [RemoteControlOutcome.connected, .alreadyConnected, .inProgress] {
            XCTAssertFalse(outcome.isFailure, "\(outcome)")
        }
    }

    func testTheReportSaysHowManySessionsThereWereThenOneLineEach() {
        let report = RemoteControl.report([
            (name: "linkC · Fix the relay", outcome: .connected),
            (name: "linkC · Claude 2", outcome: .alreadyConnected),
            (name: "june", outcome: .failed("Remote Control requires a claude.ai subscription.")),
        ])
        XCTAssertEqual(report, """
            3 Claude Code sessions are open in linkC.
            linkC · Fix the relay: connected
            linkC · Claude 2: already connected
            june: failed: Remote Control requires a claude.ai subscription.
            """)
    }

    func testOneSessionIsCountedInTheSingular() {
        XCTAssertEqual(RemoteControl.report([(name: "linkC", outcome: .connected)]),
                       "1 Claude Code session is open in linkC.\nlinkC: connected")
    }

    func testNoSessionsAreReportedAsSuch() {
        XCTAssertEqual(RemoteControl.report([]), "No Claude Code session is open in linkC.")
    }

    // MARK: - One session's run

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    private let sessionName = "linkC · Claude"
    private let enabled = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0))
    private let neverMindHighlighted = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 1))

    private func newRun(baseline: RemoteControlScreen.Reading = .nothing) -> RemoteControlRun {
        RemoteControlRun(name: sessionName, startedAt: start, baseline: baseline)
    }

    func testASessionAlreadyConnectedGetsNothingTyped() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .connected, isReadyToType: true, now: at(0)), .none)
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    /// A panel the user left open is theirs: nothing is pressed in it, and the session is connected.
    func testASessionShowingItsStatusPanelBeforeTypingIsLeftAloneAndAlreadyConnected() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .statusPanel(panel(highlighted: 2)), isReadyToType: true, now: at(0)), .none)
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    func testAPanelThatSaysTheSessionIsNotConnectedBeforeTypingIsAFailure() {
        var run = newRun()
        let reading = RemoteControlScreen.Reading.statusPanel(panel(highlighted: 2, failure: "Remote Control isn't connected."))
        XCTAssertEqual(run.advance(reading: reading, isReadyToType: true, now: at(0)), .none)
        XCTAssertEqual(run.outcome, .failed("Remote Control isn't connected."))
    }

    /// A pill that says it is connecting is not a reason to hold the command back: it is typed as on any idle screen.
    func testAConnectingPillBeforeTypingDoesNotHoldTheCommand() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .connecting, isReadyToType: true, now: at(0)), .type("/remote-control linkC · Claude"))
    }

    func testABusySessionIsWaitedForAndNeverTypedInto() {
        var run = newRun()
        for seconds in stride(from: 0.0, through: 100, by: 10) {
            XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: false, now: at(seconds)), .none, "\(seconds)")
        }
        XCTAssertNil(run.outcome)
    }

    func testAnIdleSessionIsTypedIntoOnceWithItsName() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, now: at(3)), .type("/remote-control linkC · Claude"))
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, now: at(4)), .none, "typed once")
        XCTAssertNil(run.outcome)
    }

    func testADialogOnScreenIsNotTypedInto() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(0)), .none)
        XCTAssertNil(run.outcome)
    }

    func testASessionThatStaysBusyFailsWithTheTimeItWaited() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: false, now: at(RemoteControl.idleBound))
        XCTAssertNil(run.outcome, "at the bound it still waits")
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: false, now: at(RemoteControl.idleBound + 1)), .none)
        XCTAssertEqual(run.outcome, .failed("still busy after 2 minutes"))
    }

    func testTheFooterSayingActiveEndsTheRunConnected() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        XCTAssertEqual(run.advance(reading: .connected, isReadyToType: true, now: at(2)), .none)
        XCTAssertEqual(run.outcome, .connected)
    }

    func testAFailureEndsTheRunWithItsReason() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .failed("Remote Control isn't connected."), isReadyToType: true, now: at(2))
        XCTAssertEqual(run.outcome, .failed("Remote Control isn't connected."))
    }

    /// A finished run takes no more readings.
    func testAFinishedRunStaysFinished() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .connected, isReadyToType: true, now: at(1))
        XCTAssertEqual(run.advance(reading: .failed("late"), isReadyToType: true, now: at(2)), .none)
        XCTAssertEqual(run.outcome, .connected)
    }

    // MARK: A draft or a menu in the way

    /// The user's unsent text is theirs: the command would be appended to it and submitted with it. The wait is
    /// the busy session's, and when it runs out the result says what was in the way.
    func testUnsentTextInThePromptIsNeverTypedIntoAndTheFailureSaysSo() {
        var run = newRun()
        for seconds in stride(from: 0.0, through: RemoteControl.idleBound, by: 10) {
            XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: .unsentText, now: at(seconds)), .none, "\(seconds)")
        }
        XCTAssertNil(run.outcome, "at the bound it still waits")
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: .unsentText, now: at(RemoteControl.idleBound + 1)), .none)
        XCTAssertEqual(run.outcome, .failed("unsent text in its prompt"))
        XCTAssertEqual(run.outcome?.text, "failed: unsent text in its prompt")
    }

    /// Another picker or dialog would take the digits and Enter: nothing is typed, and the failure says a menu is open.
    func testAMenuInTheWayIsNeverTypedIntoAndTheFailureSaysSo() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: .menu, now: at(0)), .none)
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: .menu, now: at(RemoteControl.idleBound + 1)), .none)
        XCTAssertEqual(run.outcome, .failed("a menu is open in it"))
        XCTAssertEqual(run.outcome?.text, "failed: a menu is open in it")
    }

    /// A draft sent or cleared inside the wait lets the command go in.
    func testTheCommandIsTypedOnceTheBlockerIsGone() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: .unsentText, now: at(0)), .none)
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, blockedBy: nil, now: at(30)), .type("/remote-control linkC · Claude"))
    }

    /// What blocks is told only for the last look: a session busy at the end is busy, whatever blocked it before.
    func testABusySessionAtTheBoundIsBusyNotBlocked() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, blockedBy: .menu, now: at(0))
        _ = run.advance(reading: .nothing, isReadyToType: false, blockedBy: nil, now: at(RemoteControl.idleBound + 1))
        XCTAssertEqual(run.outcome, .failed("still busy after 2 minutes"))
    }

    /// What the screen and the user's typing say is in the way of an idle session.
    func testWhatIsInTheWayFollowsTheScreenAndTheTyping() {
        var draft = UserTyping()
        draft.record(keys("fix"), at: at(0))
        let clean = UserTyping()
        typealias Blocker = RemoteControlRun.Blocker
        XCTAssertEqual(Blocker(input: .menu, typing: clean), .menu)
        XCTAssertEqual(Blocker(input: .menu, typing: draft), .menu)
        XCTAssertNil(Blocker(input: .empty, typing: draft), "a prompt seen empty holds no draft, whatever was typed")
        XCTAssertEqual(Blocker(input: .text, typing: draft), .unsentText)
        XCTAssertNil(Blocker(input: .text, typing: clean), "text the user never typed is the dimmed example")
        XCTAssertEqual(Blocker(input: .unrecognized, typing: draft), .unsentText)
        XCTAssertNil(Blocker(input: .unrecognized, typing: clean))
    }

    // MARK: - What the user typed

    private func keys(_ text: String) -> ArraySlice<UInt8> { Array(text.utf8)[...] }

    func testTypingIsADraftUntilEnterOrControlCEndsIt() {
        var typing = UserTyping()
        XCTAssertFalse(typing.hasUnsentText)
        XCTAssertNil(typing.lastKeysAt)

        typing.record(keys("fix the"), at: at(0))
        XCTAssertTrue(typing.hasUnsentText)
        typing.record(keys("\r"), at: at(1))
        XCTAssertFalse(typing.hasUnsentText, "Enter sends it")

        typing.record(keys("again"), at: at(2))
        XCTAssertTrue(typing.hasUnsentText)
        typing.record(keys("\u{3}"), at: at(3))
        XCTAssertFalse(typing.hasUnsentText, "Control-C clears the prompt")
        XCTAssertEqual(typing.lastKeysAt, at(3))
    }

    /// A paste with line breaks inside it, and Alt+Enter, put text in the prompt rather than send it.
    func testAPasteOrALineBreakKeyIsADraft() {
        var typing = UserTyping()
        typing.record(keys("\u{1b}[200~one\rtwo\u{1b}[201~"), at: at(0))
        XCTAssertTrue(typing.hasUnsentText)
        typing.record(keys("\r"), at: at(1))
        typing.record(keys("\u{1b}\r"), at: at(2))
        XCTAssertTrue(typing.hasUnsentText)
        typing.record(keys("\u{1b}[A"), at: at(3))
        XCTAssertTrue(typing.hasUnsentText, "an arrow may have recalled earlier text")
    }

    /// Keys pressed while the agent starts, or asks for permission, answer its own questions.
    func testKeysThatAnswerTheAgentAreNotADraftButStillCountAsTyping() {
        var typing = UserTyping()
        typing.record(keys("1"), at: at(0), answersTheAgent: true)
        XCTAssertFalse(typing.hasUnsentText)
        XCTAssertEqual(typing.lastKeysAt, at(0))
        typing.record(keys("fix"), at: at(1))
        typing.record(keys("1"), at: at(2), answersTheAgent: true)
        XCTAssertTrue(typing.hasUnsentText, "a draft already there stays")
    }

    func testTheUserIsTypingForTenSecondsAfterTheirLastKey() {
        var typing = UserTyping()
        XCTAssertFalse(typing.isTyping(at: at(0)))
        typing.record(keys("a"), at: at(0))
        XCTAssertTrue(typing.isTyping(at: at(9.9)))
        XCTAssertFalse(typing.isTyping(at: at(10)))
        XCTAssertEqual(RemoteControl.userQuiet, 10)
    }

    // MARK: The dialog

    func testTheDialogIsAnsweredOnceItHasBeenOnScreenForASecond() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(2)), .none, "just appeared")
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(2.9)), .none, "not a full second yet")
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(3)), .press([.enter]))
        XCTAssertNil(run.outcome)
    }

    func testTheDialogsAnswerFollowsTheHighlight() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: neverMindHighlighted, isReadyToType: true, now: at(2))
        XCTAssertEqual(run.advance(reading: neverMindHighlighted, isReadyToType: true, now: at(3)), .press([.number(1)]))
    }

    /// The dialog goes away and the footer comes up: connected.
    func testTheAnsweredDialogGoingAwayAndTheFooterComingUpEndsConnected() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(2))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(3))
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(4))
        _ = run.advance(reading: .connected, isReadyToType: true, now: at(5))
        XCTAssertEqual(run.outcome, .connected)
    }

    /// A key pressed too soon is ignored: the screen is re-read before the same key is pressed again, and a
    /// second press is the last.
    func testADialogThatIgnoresTheAnswerIsAnsweredOnceMoreThenTheRunFails() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(2))
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(3)), .press([.enter]))
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(3.5)), .none, "the screen is not re-read yet")
        XCTAssertEqual(run.advance(reading: neverMindHighlighted, isReadyToType: true, now: at(3 + RemoteControl.answerSettle)),
                       .press([.number(1)]), "the second try reads the screen again")
        XCTAssertNil(run.outcome)
        XCTAssertEqual(run.advance(reading: neverMindHighlighted, isReadyToType: true, now: at(3 + 2 * RemoteControl.answerSettle)), .none)
        XCTAssertEqual(run.outcome, .failed("the Remote Control dialog did not take the answer"))
    }

    func testADialogWhoseHighlightCannotBeReadFailsWithoutPressingAnything() {
        var run = newRun()
        let unreadable = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: nil))
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: unreadable, isReadyToType: true, now: at(2))
        XCTAssertEqual(run.advance(reading: unreadable, isReadyToType: true, now: at(3)), .none)
        XCTAssertEqual(run.outcome, .failed("the Remote Control dialog is on screen but linkC cannot tell which option is highlighted"))
    }

    /// A dialog that comes back is waited for again from the start.
    func testADialogThatGoesAwayAndComesBackIsWaitedForAgain() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(1))
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(1.5))
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(2)), .none)
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(2.5)), .none)
        XCTAssertEqual(run.advance(reading: enabled, isReadyToType: true, now: at(3)), .press([.enter]))
    }

    // MARK: The panel a connected session opens

    /// With the pill a bare `/rc` the check before typing misses a live connection, so the panel is where
    /// most already-connected sessions are found: the typed command opens it.
    private func runWithThePanelOpen(highlighted: Int? = 2, failure: String? = nil) -> RemoteControlRun {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        let action = run.advance(reading: .statusPanel(panel(highlighted: highlighted, failure: failure)), isReadyToType: true, now: at(2))
        XCTAssertEqual(action, .press([.escape]), "Escape first")
        XCTAssertNil(run.outcome, "not over until the panel is closed")
        return run
    }

    func testThePanelAfterTypingIsClosedWithEscapeAndThenTheSessionWasAlreadyConnected() {
        var run = runWithThePanelOpen()
        XCTAssertEqual(run.advance(reading: .nothing, isReadyToType: true, now: at(2 + RemoteControl.answerSettle)), .none)
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    func testThePanelGoingAwayAndTheFooterSayingActiveStillReportsAlreadyConnected() {
        var run = runWithThePanelOpen()
        _ = run.advance(reading: .connected, isReadyToType: true, now: at(3))
        XCTAssertEqual(run.outcome, .alreadyConnected, "it was connected before this run typed anything")
    }

    /// If Escape did not close it, the pointer goes to Continue and the screen is read before Enter.
    func testAPanelThatStaysOpenIsLeftThroughContinue() {
        var run = runWithThePanelOpen(highlighted: 2)
        let open = RemoteControlScreen.Reading.statusPanel(panel(highlighted: 2))
        XCTAssertEqual(run.advance(reading: open, isReadyToType: true, now: at(3)), .none, "the screen is not re-read yet")
        XCTAssertEqual(run.advance(reading: open, isReadyToType: true, now: at(2 + RemoteControl.answerSettle)), .press([.enter]))
        XCTAssertNil(run.outcome)
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(2 + 2 * RemoteControl.answerSettle))
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    /// Enter on Disconnect would disconnect the user: the pointer is moved first, and Enter comes only when
    /// the screen shows it on Continue.
    func testAPanelWithDisconnectHighlightedIsNeverEnteredUntilContinueIs() {
        var run = runWithThePanelOpen(highlighted: 0)
        var pressed: [[RemoteControlKey]] = []
        var seconds = 2.0
        func look(at highlighted: Int) {
            seconds += RemoteControl.answerSettle
            if case .press(let keys) = run.advance(reading: .statusPanel(panel(highlighted: highlighted)), isReadyToType: true, now: at(seconds)) {
                pressed.append(keys)
                XCTAssertFalse(keys.contains(.enter) && highlighted != 2, "Enter with the pointer on \(highlighted)")
            }
        }
        look(at: 0)
        XCTAssertEqual(pressed, [[.down, .down]])
        look(at: 2)
        XCTAssertEqual(pressed, [[.down, .down], [.enter]])
        XCTAssertNil(run.outcome)
    }

    func testAPanelWhosePointerCannotBeReadIsNotPressed() {
        var run = runWithThePanelOpen()
        let hidden = RemoteControlScreen.Reading.statusPanel(panel(highlighted: nil))
        XCTAssertEqual(run.advance(reading: hidden, isReadyToType: true, now: at(2 + RemoteControl.answerSettle)), .none)
        XCTAssertEqual(run.outcome, .failed("the Remote Control panel is still open and linkC cannot tell which item is highlighted"))
    }

    func testAPanelThatNothingCanCloseFailsAfterTheKeysAreTried() {
        var run = runWithThePanelOpen(highlighted: 0)
        var seconds = 2.0
        var presses = 0
        while run.outcome == nil, seconds < 60 {
            seconds += RemoteControl.answerSettle
            if case .press(let keys) = run.advance(reading: .statusPanel(panel(highlighted: keysHighlight(afterPresses: presses))),
                                                   isReadyToType: true, now: at(seconds)) {
                presses += 1
                XCTAssertFalse(keys.contains(.enter) && keysHighlight(afterPresses: presses - 1) != 2)
            }
        }
        XCTAssertEqual(run.outcome, .failed("the Remote Control panel would not close"))
        XCTAssertLessThanOrEqual(presses, 3, "a down move, then Enter, nothing more")
    }

    /// Where the pointer stands in a panel that ignores Escape and Enter but takes the arrows.
    private func keysHighlight(afterPresses presses: Int) -> Int { presses == 0 ? 0 : 2 }

    func testTheKeysInThePanelAreSpacedByTheSettleTime() {
        var run = runWithThePanelOpen(highlighted: 0)
        let open = RemoteControlScreen.Reading.statusPanel(panel(highlighted: 0))
        XCTAssertEqual(run.advance(reading: open, isReadyToType: true, now: at(2 + RemoteControl.answerSettle - 0.1)), .none)
    }

    /// The panel says the session is not connected after all: it is closed, then the run reports why.
    func testAPanelThatSaysItIsNotConnectedEndsAsAFailureOnceClosed() {
        var run = runWithThePanelOpen(highlighted: 2, failure: "disabled after repeated failures · restart to retry")
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(2 + RemoteControl.answerSettle))
        XCTAssertEqual(run.outcome, .failed("disabled after repeated failures · restart to retry"))
    }

    /// A failure on the screen where the panel was is the key's doing, an accidental Disconnect included.
    func testAFailureAppearingWhereThePanelWasIsReported() {
        var run = runWithThePanelOpen()
        _ = run.advance(reading: .failed("Remote Control disconnected."), isReadyToType: true, now: at(2 + RemoteControl.answerSettle))
        XCTAssertEqual(run.outcome, .failed("Remote Control disconnected."))
    }

    /// The same line was on screen before the run began, so it is not the panel's doing.
    func testAFailureThatWasThereBeforeTheRunDoesNotSpoilAClosedPanel() {
        let old = RemoteControlScreen.Reading.failed("Remote Control disconnected.")
        var run = newRun(baseline: old)
        _ = run.advance(reading: old, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .statusPanel(panel(highlighted: 2)), isReadyToType: true, now: at(2))
        _ = run.advance(reading: old, isReadyToType: true, now: at(2 + RemoteControl.answerSettle))
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    // MARK: The pill says it is still connecting

    func testAConnectingPillKeepsTheRunWatching() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .connecting, isReadyToType: true, now: at(10))
        XCTAssertNil(run.outcome)
        _ = run.advance(reading: .connected, isReadyToType: true, now: at(12))
        XCTAssertEqual(run.outcome, .connected)
    }

    func testAPillThatNeverLeavesConnectingFailsAtTheBoundSayingSo() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .connecting, isReadyToType: true, now: at(RemoteControl.watchBound))
        XCTAssertNil(run.outcome, "at the bound it still watches")
        _ = run.advance(reading: .connecting, isReadyToType: true, now: at(RemoteControl.watchBound + 1))
        XCTAssertEqual(run.outcome, .failed("still connecting after 20 s"))
    }

    func testNoSignWithinTheBoundFails() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(RemoteControl.watchBound))
        XCTAssertNil(run.outcome, "at the bound it still watches")
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(RemoteControl.watchBound + 1))
        XCTAssertEqual(run.outcome, .failed("no sign of Remote Control within 20 s"))
    }

    /// Pressing the dialog's answer starts the wait again: the connection takes its own time.
    func testTheWaitForTheFooterStartsAfterTheDialogIsAnswered() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(15))
        _ = run.advance(reading: enabled, isReadyToType: true, now: at(16))
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(30))
        XCTAssertNil(run.outcome)
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(16 + RemoteControl.watchBound + 1))
        XCTAssertEqual(run.outcome, .failed("no sign of Remote Control within 20 s"))
    }

    /// A failure the screen showed before the command was typed is still on it just after: it is not this attempt's.
    func testAFailureAlreadyOnScreenBeforeTypingIsIgnoredAtFirst() {
        let stale = RemoteControlScreen.Reading.failed("Remote Control requires a claude.ai subscription.")
        var run = newRun(baseline: stale)
        _ = run.advance(reading: stale, isReadyToType: true, now: at(0))
        _ = run.advance(reading: stale, isReadyToType: true, now: at(1))
        XCTAssertNil(run.outcome)
        _ = run.advance(reading: .failed("Remote Control isn't connected."), isReadyToType: true, now: at(2))
        XCTAssertEqual(run.outcome, .failed("Remote Control isn't connected."), "a different failure is this attempt's")
    }

    /// The same failure again, once the CLI has had time to show something else, is this attempt's.
    func testTheSameFailureStillThereAfterTheGraceIsThisAttemptsResult() {
        let stale = RemoteControlScreen.Reading.failed("Remote Control requires a claude.ai subscription.")
        var run = newRun(baseline: stale)
        _ = run.advance(reading: stale, isReadyToType: true, now: at(0))
        _ = run.advance(reading: stale, isReadyToType: true, now: at(RemoteControl.staleFailureGrace))
        XCTAssertNil(run.outcome)
        _ = run.advance(reading: stale, isReadyToType: true, now: at(RemoteControl.staleFailureGrace + 0.5))
        XCTAssertEqual(run.outcome, .failed("Remote Control requires a claude.ai subscription."))
    }

    func testAnOldFailureDoesNotStopATypedCommandFromConnecting() {
        let stale = RemoteControlScreen.Reading.failed("Remote Control isn't connected.")
        var run = newRun(baseline: stale)
        _ = run.advance(reading: stale, isReadyToType: true, now: at(0))
        _ = run.advance(reading: .connected, isReadyToType: true, now: at(2))
        XCTAssertEqual(run.outcome, .connected)
    }

    // MARK: Failing from outside

    func testAFailureTheCallerFindsEndsTheRun() {
        var run = newRun()
        run.fail("its session ended first")
        XCTAssertEqual(run.outcome, .failed("its session ended first"))
        XCTAssertEqual(run.advance(reading: .connected, isReadyToType: true, now: at(1)), .none)
        XCTAssertEqual(run.outcome, .failed("its session ended first"))
    }
}
