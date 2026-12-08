import XCTest
@testable import LinkCKit

/// The panel's refreshes each run at their own interval, from when they last ran. Showing the panel runs
/// only what has gone stale, so a panel that comes and goes (another Space, the app hidden) costs no more
/// than one left open.
final class RefreshScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testTheFirstShowRunsEverything() {
        var schedule = RefreshSchedule.panel
        XCTAssertEqual(Set(schedule.takeDue(at: start)), Set(PanelRefresh.allCases))
    }

    func testFiveMinutesOfTicksRunEachRefreshAtItsInterval() {
        var schedule = RefreshSchedule.panel
        var runs: [PanelRefresh: Int] = [:]
        for refresh in schedule.takeDue(at: start) { runs[refresh, default: 0] += 1 }
        for tick in 1...60 {
            for refresh in schedule.takeDue(at: at(Double(tick) * 5)) { runs[refresh, default: 0] += 1 }
        }
        // The show at 0 s, then one run per interval up to 300 s.
        XCTAssertEqual(runs[.sessions], 61, "every 5 s")
        XCTAssertEqual(runs[.servers], 21, "every 15 s")
        XCTAssertEqual(runs[.updateCheck], 11, "every 30 s")
        XCTAssertEqual(runs[.codexUsage], 2, "every 300 s")
        XCTAssertEqual(runs[.agyUsage], 2, "every 300 s")
        XCTAssertEqual(runs[.dshUsage], 2, "every 300 s")
        XCTAssertEqual(runs[.openCodeUsage], 2, "every 300 s")
    }

    func testATimerTickThatFiresALittleEarlyStillRunsWhatIsDue() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        XCTAssertEqual(Set(schedule.takeDue(at: at(4.9))), [.sessions])
        XCTAssertEqual(Set(schedule.takeDue(at: at(14.9))), [.sessions, .servers])
    }

    func testATickBeforeAnythingIsDueRunsNothing() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        XCTAssertEqual(schedule.takeDue(at: at(2)), [])
    }

    func testShowingAgainSoonRunsOnlyWhatHasGoneStale() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        // Hidden after a moment, back 20 s after the first show.
        XCTAssertEqual(Set(schedule.takeDue(at: at(20))), [.sessions, .servers])
    }

    func testShowingAgainAfterALongAbsenceRunsEverything() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        XCTAssertEqual(Set(schedule.takeDue(at: at(400))), Set(PanelRefresh.allCases))
    }

    func testAPanelThatComesAndGoesStillRefreshesTheSlowSources() {
        // Shown for 10 s out of every 20 s: no tick ever lands 30 s after a show, but the update check
        // still runs every 30 s.
        var schedule = RefreshSchedule.panel
        var updateRuns: [TimeInterval] = []
        for cycle in 0..<9 {
            let shownAt = Double(cycle) * 20
            for offset in [0.0, 5.0, 10.0] {
                if schedule.takeDue(at: at(shownAt + offset)).contains(.updateCheck) {
                    updateRuns.append(shownAt + offset)
                }
            }
        }
        XCTAssertEqual(updateRuns, [0, 30, 60, 90, 120, 150])
    }

    func testATickThatRunsLateDoesNotPushTheNextRunAWholeIntervalBack() {
        // A busy main thread runs one tick's refreshes late; the timer's next tick still fires on time.
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        XCTAssertTrue(schedule.takeDue(at: at(6.5)).contains(.sessions))
        XCTAssertTrue(schedule.takeDue(at: at(10)).contains(.sessions))
    }

    func testAClockSetBackStillRefreshes() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        XCTAssertEqual(Set(schedule.takeDue(at: at(-3600))), Set(PanelRefresh.allCases))
    }

    func testTheResultFollowsTheDeclarationOrder() {
        var schedule = RefreshSchedule.panel
        XCTAssertEqual(schedule.takeDue(at: start), PanelRefresh.allCases)
    }

    /// A refresh run out of turn counts as run: it is next due an interval later, not on the next tick.
    func testARefreshRunOutOfTurnIsNotDueAgainUntilItsIntervalPasses() {
        var schedule = RefreshSchedule.panel
        _ = schedule.takeDue(at: start)
        schedule.recordRun(.agyUsage, at: at(100))
        XCTAssertFalse(schedule.takeDue(at: at(105)).contains(.agyUsage))
        XCTAssertFalse(schedule.takeDue(at: at(396)).contains(.agyUsage), "300 s from the run at 100 s, less the tick's slack")
        XCTAssertTrue(schedule.takeDue(at: at(400)).contains(.agyUsage))
    }

    /// The refresh that asks an agent for its usage, for an agent that is switched on in Settings.
    func testEachAskedAgentHasItsOwnRefresh() {
        XCTAssertEqual(PanelRefresh.askingUsage(of: .agy), .agyUsage)
        XCTAssertEqual(PanelRefresh.askingUsage(of: .dsh), .dshUsage)
        XCTAssertEqual(PanelRefresh.askingUsage(of: .opencode), .openCodeUsage)
        for agent in [AgentKind.claude, .codex, .cursor, .grok, .freebuff, .kilo, .crush, .shell] {
            XCTAssertNil(PanelRefresh.askingUsage(of: agent), "\(agent)")
        }
    }
}
