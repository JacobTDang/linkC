import XCTest
@testable import LinkCKit

/// What a Claude status-line reading says about a limit the screen seems to show. A reading counts
/// only while it is current: inside `AgentUsage.staleAfter`, and for a window only until it resets.
final class ClaudeLimitEvidenceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func window(_ label: String, _ percent: Double?, resetsIn: TimeInterval? = 3600) -> UsageWindow {
        UsageWindow(label: label, usedPercent: percent, tokens: nil, resetsAt: resetsIn.map { now.addingTimeInterval($0) })
    }

    private func reading(_ windows: [UsageWindow], age: TimeInterval? = 30) -> AgentUsage {
        AgentUsage(agent: .claude, windows: windows, planType: nil,
                   observedAt: age.map { now.addingTimeInterval(-$0) }, unavailableReason: nil)
    }

    func testNoReadingIsNoEvidence() {
        XCTAssertEqual(ClaudeLimitEvidence.of(nil, now: now), .noEvidence)
    }

    /// The owner's case: weekly at 96%, nothing at its limit.
    func testAFreshReadingWithNoWindowAtItsLimitSaysUnderLimit() {
        let usage = reading([window("5h", 12), window("7d", 96)])
        XCTAssertEqual(ClaudeLimitEvidence.of(usage, now: now), .underLimit)
    }

    func testAFreshReadingWithAWindowAtOneHundredSaysAtLimit() {
        let spent = window("5h", 100)
        let usage = reading([spent, window("7d", 40)])
        XCTAssertEqual(ClaudeLimitEvidence.of(usage, now: now), .atLimit(window: spent))
    }

    /// The same line `LimitCooldown` reads as exhausted: a provider rounds a spent window to 100.
    func testTheLimitStartsWhereLimitCooldownCallsAWindowExhausted() {
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("5h", 99.4)]), now: now), .underLimit)
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("5h", 99.5)]), now: now), .atLimit(window: window("5h", 99.5)))
    }

    func testAStaleReadingIsNoEvidenceEitherWay() {
        let old = AgentUsage.staleAfter + 1
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("7d", 96)], age: old), now: now), .noEvidence)
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("5h", 100)], age: old), now: now), .noEvidence)
    }

    func testAReadingJustInsideTheStaleLineStillCounts() {
        let usage = reading([window("7d", 96)], age: AgentUsage.staleAfter - 1)
        XCTAssertEqual(ClaudeLimitEvidence.of(usage, now: now), .underLimit)
    }

    func testAReadingWithNoTimestampIsNoEvidence() {
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("7d", 96)], age: nil), now: now), .noEvidence)
    }

    /// A window that has reset describes a window that has moved on: it is neither at its limit nor
    /// proof of being under it.
    func testAWindowPastItsResetIsLeftOut() {
        let spentButReset = window("5h", 100, resetsIn: -60)
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([spentButReset, window("7d", 40)]), now: now), .underLimit,
                       "the reset window no longer counts as at its limit")
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([spentButReset]), now: now), .noEvidence,
                       "with every window reset the reading says nothing about now")
    }

    func testAWindowWithNoPercentSaysNothing() {
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("5h", nil)]), now: now), .noEvidence)
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("5h", nil), window("7d", 30)]), now: now), .underLimit)
    }

    func testAWindowWithNoResetTimeStillCounts() {
        XCTAssertEqual(ClaudeLimitEvidence.of(reading([window("7d", 96, resetsIn: nil)]), now: now), .underLimit)
    }
}
