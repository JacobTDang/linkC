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

    func testTheProjectIsTheFoldersLastComponent() {
        XCTAssertEqual(RemoteControl.name(cwd: "/Users/me/Projects/linkC/", title: "x"), "linkC · x")
        XCTAssertEqual(RemoteControl.name(cwd: "/", title: nil), "/")
    }

    func testTheCommandIsTheSlashCommandWithTheName() {
        XCTAssertEqual(RemoteControl.command(named: "linkC · Claude"), "/remote-control linkC · Claude")
    }

    // MARK: - Keys

    private func dialog(enable: Int = 0, number: Int? = 1, highlighted: Int?, count: Int = 2) -> RemoteControlScreen.Dialog {
        .init(enableIndex: enable, enableNumber: number, highlightedIndex: highlighted, optionCount: count)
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

    func testArrowsThenEnterAnswerADialogWithNoNumbers() {
        XCTAssertEqual(dialog(number: nil, highlighted: 1).keysToEnable, [.up, .enter])
        XCTAssertEqual(dialog(enable: 1, number: nil, highlighted: 0).keysToEnable, [.down, .enter])
        XCTAssertEqual(dialog(enable: 2, number: nil, highlighted: 0, count: 3).keysToEnable, [.down, .down, .enter])
    }

    /// Nothing says where the pointer is, so no key is chosen: pressing Enter might turn Remote Control down.
    func testNoKeysAreChosenWhenTheHighlightIsUnknownAndTheOptionsHaveNoNumbers() {
        XCTAssertNil(dialog(number: nil, highlighted: nil).keysToEnable)
    }

    func testANumberedDialogIsAnsweredByNumberEvenWhenTheHighlightIsUnknown() {
        XCTAssertEqual(dialog(highlighted: nil).keysToEnable, [.number(1)])
    }

    func testEachKeyIsWhatTheTerminalSends() {
        XCTAssertEqual(RemoteControlKey.enter.sequence, "\r")
        XCTAssertEqual(RemoteControlKey.escape.sequence, "\u{1b}")
        XCTAssertEqual(RemoteControlKey.up.sequence, "\u{1b}[A")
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
    private let enabled = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 0, optionCount: 2))
    private let neverMindHighlighted = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: 1, highlightedIndex: 1, optionCount: 2))

    private func newRun(baseline: RemoteControlScreen.Reading = .nothing) -> RemoteControlRun {
        RemoteControlRun(name: sessionName, startedAt: start, baseline: baseline)
    }

    func testASessionAlreadyConnectedGetsNothingTyped() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .connected, isReadyToType: true, now: at(0)), .none)
        XCTAssertEqual(run.outcome, .alreadyConnected)
    }

    /// The footer can be hidden by a narrow terminal, and then the panel is what shows: it is closed, not left waiting for a key.
    func testASessionShowingItsStatusPanelBeforeTypingIsLeftAloneAndAlreadyConnected() {
        var run = newRun()
        XCTAssertEqual(run.advance(reading: .statusPanel, isReadyToType: true, now: at(0)), .none)
        XCTAssertEqual(run.outcome, .alreadyConnected)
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
        let unreadable = RemoteControlScreen.Reading.dialog(.init(enableIndex: 0, enableNumber: nil, highlightedIndex: nil, optionCount: 2))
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

    // MARK: The panel, the wait and a failure left from before

    func testTheStatusPanelAfterTypingIsClosedAndTheSessionWasAlreadyConnected() {
        var run = newRun()
        _ = run.advance(reading: .nothing, isReadyToType: true, now: at(0))
        XCTAssertEqual(run.advance(reading: .statusPanel, isReadyToType: true, now: at(2)), .press([.escape]))
        XCTAssertEqual(run.outcome, .alreadyConnected)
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
