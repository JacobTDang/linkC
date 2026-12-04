import XCTest
@testable import LinkCKit

final class SessionWorkTests: XCTestCase {
    /// A turn that works is at work however many subagents run.
    func testAWorkingTurnIsTheTurn() {
        XCTAssertEqual(SessionWork.of(state: .working, subagents: 0), .turn)
        XCTAssertEqual(SessionWork.of(state: .working, subagents: 3), .turn)
    }

    /// A session whose own turn ended while its subagents still run is at work.
    func testATurnThatEndedWithSubagentsRunningIsAtWork() {
        for state in [SessionState.finished, .waitingIdle, .ready] {
            XCTAssertEqual(SessionWork.of(state: state, subagents: 2), .subagents(2), "\(state)")
            XCTAssertTrue(SessionWork.of(state: state, subagents: 2).isAtWork, "\(state)")
        }
    }

    /// A permission wait or an error still comes first; an ended session has nothing running; and a session
    /// that is only starting (a restored one has no history yet) reads as starting, whatever count is known.
    func testWhatNeedsYouEndedOrStartingIsNeverAtWork() {
        for state in [SessionState.waitingPermission, .error, .ended, .starting] {
            XCTAssertEqual(SessionWork.of(state: state, subagents: 2), .notAtWork, "\(state)")
            XCTAssertFalse(SessionWork.of(state: state, subagents: 2).isAtWork, "\(state)")
        }
    }

    /// With no subagents running, every state but `working` is not at work: the count falling to
    /// zero hands the session back to its own state.
    func testWithNoSubagentsOnlyAWorkingTurnIsAtWork() {
        for state in SessionState.allCases {
            let work = SessionWork.of(state: state, subagents: 0)
            XCTAssertEqual(work.isAtWork, state == .working, "\(state)")
        }
        XCTAssertEqual(SessionWork.of(state: .finished, subagents: -1), .notAtWork, "a count below zero is no subagents")
    }

    func testTheCoarseActivityFollowsTheSameRule() {
        XCTAssertEqual(SessionWork.of(activity: .busy, subagents: 0), .turn)
        XCTAssertEqual(SessionWork.of(activity: .busy, subagents: 2), .turn)
        XCTAssertEqual(SessionWork.of(activity: .idle, subagents: 2), .subagents(2))
        XCTAssertEqual(SessionWork.of(activity: .starting, subagents: 1), .notAtWork)
        XCTAssertEqual(SessionWork.of(activity: .idle, subagents: 0), .notAtWork)
        XCTAssertEqual(SessionWork.of(activity: .starting, subagents: 0), .notAtWork)
    }

    /// Where a view reads one state word, work held by subagents reads as `working`; anything else
    /// reads as its own state.
    func testWorkHeldBySubagentsShowsAsTheWorkingState() {
        XCTAssertEqual(SessionWork.shown(state: .finished, subagents: 2), .working)
        XCTAssertEqual(SessionWork.shown(state: .waitingIdle, subagents: 1), .working)
        XCTAssertEqual(SessionWork.shown(state: .finished, subagents: 0), .finished)
        XCTAssertEqual(SessionWork.shown(state: .waitingPermission, subagents: 2), .waitingPermission)
        XCTAssertEqual(SessionWork.shown(state: .error, subagents: 2), .error)
        XCTAssertEqual(SessionWork.shown(state: .working, subagents: 2), .working)
    }

    func testSubagentWordsAreCounted() {
        XCTAssertEqual(SessionWork.words(1), "1 subagent")
        XCTAssertEqual(SessionWork.words(2), "2 subagents")
    }
}
