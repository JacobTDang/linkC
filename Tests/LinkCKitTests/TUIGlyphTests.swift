import XCTest
@testable import LinkCKit

/// How the TUI shell draws a status: one glyph in one tone.
final class TUIGlyphTests: XCTestCase {
    func testASessionThatWantsYouIsTheCoralTarget() {
        XCTAssertEqual(TUIGlyph.session(state: .waitingPermission, tone: .attention, limited: false), .needsYou)
        XCTAssertEqual(TUIGlyph.session(state: .finished, tone: .attention, limited: false), .needsYou)
    }

    func testAnErrorIsARedCrossUnlessItIsAUsageLimit() {
        XCTAssertEqual(TUIGlyph.session(state: .error, tone: .error, limited: false), .error)
        XCTAssertEqual(TUIGlyph.session(state: .error, tone: .error, limited: true), .limited)
    }

    func testWorkStartingAndRest() {
        XCTAssertEqual(TUIGlyph.session(state: .working, tone: .working, limited: false), .working)
        XCTAssertEqual(TUIGlyph.session(state: .starting, tone: .quiet, limited: false), .starting)
        XCTAssertEqual(TUIGlyph.session(state: .ready, tone: .quiet, limited: false), .idle)
        XCTAssertEqual(TUIGlyph.session(state: .finished, tone: .quiet, limited: false), .idle)
        XCTAssertEqual(TUIGlyph.session(state: .ended, tone: .quiet, limited: false), .idle)
    }

    func testTheGlyphsAndTones() {
        XCTAssertEqual(TUIStatus.needsYou, TUIStatus("◉", .attention))
        XCTAssertEqual(TUIStatus.working, TUIStatus("●", .working))
        XCTAssertEqual(TUIStatus.idle, TUIStatus("○", .dim))
        XCTAssertEqual(TUIStatus.starting, TUIStatus("◌", .dim))
        XCTAssertEqual(TUIStatus.limited, TUIStatus("⊘", .working))
        XCTAssertEqual(TUIStatus.error, TUIStatus("×", .error))
        XCTAssertEqual(TUIStatus.running, TUIStatus("●", .ok))
        XCTAssertEqual(TUIStatus.shell, TUIStatus("$", .secondary))
    }

    func testATerminalIsGreenWhileItRunsRedAfterAFailedExitAndDimAfterACleanOne() {
        XCTAssertEqual(TUIGlyph.terminal(.running), .running)
        XCTAssertEqual(TUIGlyph.terminal(.exited(0)), .idle)
        XCTAssertEqual(TUIGlyph.terminal(.exited(1)), .error)
        XCTAssertEqual(TUIGlyph.terminal(.exited(nil)), .error)
        XCTAssertEqual(TUIGlyph.terminalNote(.running), "")
        XCTAssertEqual(TUIGlyph.terminalNote(.exited(0)), "exited")
        XCTAssertEqual(TUIGlyph.terminalNote(.exited(2)), "exit 2")
        XCTAssertEqual(TUIGlyph.terminalNote(.exited(nil)), "killed")
    }

    func testACardReadsByItsLook() throws {
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.waitingPermission)), .needsYou)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.waitingIdle)), .needsYou)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.error)), .error)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.working)), .working)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(SessionState.starting)), .starting)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.finished)), .idle)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.of(.ready)), .idle)
        XCTAssertEqual(TUIGlyph.card(AgentCardLook.running(2)), .working)
    }

    func testATaskReadsByItsState() {
        XCTAssertEqual(TUIGlyph.task(.gating), .starting)
        XCTAssertEqual(TUIGlyph.task(.queued), .starting)
        XCTAssertEqual(TUIGlyph.task(.delivered), .starting)
        XCTAssertEqual(TUIGlyph.task(.started), .working)
        XCTAssertEqual(TUIGlyph.task(.reported), .needsYou)
        XCTAssertEqual(TUIGlyph.task(.done), .idle)
        XCTAssertEqual(TUIGlyph.task(.cancelled), .idle)
        XCTAssertEqual(TUIGlyph.task(.failed), .error)
        XCTAssertEqual(TUIGlyph.task(.expired), .error)
    }

    func testTheSpinnerStepsThroughItsFramesAndWraps() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(TUIGlyph.spinner(at: start), "⠋")
        XCTAssertEqual(TUIGlyph.spinner(at: start + TUIGlyph.spinnerInterval * 1.5), "⠙")
        let lap = TUIGlyph.spinnerInterval * Double(TUIGlyph.spinnerFrames.count)
        XCTAssertEqual(TUIGlyph.spinner(at: start + lap + 0.01), "⠋")
        XCTAssertEqual(TUIGlyph.spinnerFrames.count, 10)
    }
}
