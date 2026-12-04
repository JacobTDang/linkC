import XCTest
@testable import LinkCKit

/// What the hint bar and the menu-bar tint count across the sessions' row statuses.
final class SessionCountsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func status(_ tone: SessionRowStatus.Tone) -> SessionRowStatus {
        SessionRowStatus(text: "", tone: tone)
    }

    func testCountsWhatWorksWhatNeedsYouAndWhatIsCoral() {
        let counts = SessionCounts([status(.working), status(.working), status(.attention), status(.error), status(.quiet)])
        XCTAssertEqual(counts.working, 2)
        XCTAssertEqual(counts.needsYou, 1, "an error is not a wait for you")
        XCTAssertEqual(counts.coral, 2, "the menu bar tints for a wait and an error alike")
        XCTAssertEqual(SessionCounts([]), SessionCounts([status(.quiet)]))
    }

    private func counts(_ state: SessionState, subagents: Int) -> SessionCounts {
        SessionCounts([SessionAttention.status(
            state: state, stateChangedAt: t0, turnStartedAt: t0, lastSeen: nil, onScreen: false, rateLimited: false,
            subagents: subagents, now: t0)])
    }

    /// A finished turn nobody has seen tints the menu bar; while its subagents run the session is at work
    /// instead, and the tint comes back when they end.
    func testASessionWithRunningSubagentsCountsAsWorkingNotAsWantingYou() {
        XCTAssertEqual(counts(.finished, subagents: 2), SessionCounts(working: 1, needsYou: 0, coral: 0))
        XCTAssertEqual(counts(.ready, subagents: 1), SessionCounts(working: 1, needsYou: 0, coral: 0))
        XCTAssertEqual(counts(.finished, subagents: 0), SessionCounts(working: 0, needsYou: 1, coral: 1))
        XCTAssertEqual(counts(.ready, subagents: 0), SessionCounts(working: 0, needsYou: 0, coral: 0))
    }

    func testAPermissionWaitAndAnErrorStillCountAsWantingYouWithSubagentsRunning() {
        XCTAssertEqual(counts(.waitingPermission, subagents: 2), SessionCounts(working: 0, needsYou: 1, coral: 1))
        XCTAssertEqual(counts(.error, subagents: 2), SessionCounts(working: 0, needsYou: 0, coral: 1))
        XCTAssertEqual(counts(.working, subagents: 2), SessionCounts(working: 1, needsYou: 0, coral: 0))
    }
}
