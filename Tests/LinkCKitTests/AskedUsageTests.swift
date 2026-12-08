import XCTest
@testable import LinkCKit

/// What the agents linkC asks (agy, dsh, OpenCode) last answered, and when an answer is kept: an agent that
/// is turned off shows nothing, whether it was turned off before the ask or while the answer was on its way.
final class AskedUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func reading(_ agent: AgentKind, steps: Int = 3) -> AgentUsage {
        AgentUsage(agent: agent,
                   windows: [UsageWindow(label: "today", usedPercent: nil, tokens: nil, resetsAt: nil, requests: steps)],
                   planType: nil, observedAt: now, unavailableReason: nil)
    }

    func testAnEnabledAgentIsAskedOnceWhileAnAnswerIsOut() {
        var asked = AskedUsage()
        XCTAssertTrue(asked.startAsking(.agy, isEnabled: true))
        XCTAssertFalse(asked.startAsking(.agy, isEnabled: true), "a slow answer is not asked for twice")
        XCTAssertTrue(asked.startAsking(.dsh, isEnabled: true), "each agent has its own ask")
    }

    func testAnAnswerIsKeptAndTheAgentCanBeAskedAgain() {
        var asked = AskedUsage()
        _ = asked.startAsking(.opencode, isEnabled: true)
        asked.answered(.opencode, with: reading(.opencode), isEnabled: true)
        XCTAssertEqual(asked[.opencode], reading(.opencode))
        XCTAssertTrue(asked.startAsking(.opencode, isEnabled: true))
    }

    func testAnAgentThatIsOffIsNotAskedAndLosesItsReading() {
        var asked = AskedUsage()
        _ = asked.startAsking(.agy, isEnabled: true)
        asked.answered(.agy, with: reading(.agy), isEnabled: true)

        XCTAssertFalse(asked.startAsking(.agy, isEnabled: false))
        XCTAssertNil(asked[.agy])
    }

    func testTurningAnAgentOffDropsItsReadingAtOnce() {
        var asked = AskedUsage()
        _ = asked.startAsking(.agy, isEnabled: true)
        asked.answered(.agy, with: reading(.agy), isEnabled: true)
        _ = asked.startAsking(.dsh, isEnabled: true)
        asked.answered(.dsh, with: reading(.dsh), isEnabled: true)

        asked.switched(.agy, isEnabled: false)
        XCTAssertNil(asked[.agy])
        XCTAssertNotNil(asked[.dsh], "only the agent that was switched")
    }

    func testTurningAnAgentOnKeepsWhatItHas() {
        var asked = AskedUsage()
        _ = asked.startAsking(.agy, isEnabled: true)
        asked.answered(.agy, with: reading(.agy), isEnabled: true)
        asked.switched(.agy, isEnabled: true)
        XCTAssertEqual(asked[.agy], reading(.agy))
    }

    /// The agent was turned off after the ask went out: the answer that lands is dropped, and the agent is free to
    /// be asked again when it comes back.
    func testAnAnswerThatLandsAfterTheAgentWasTurnedOffIsDiscarded() {
        var asked = AskedUsage()
        _ = asked.startAsking(.opencode, isEnabled: true)
        asked.switched(.opencode, isEnabled: false)
        asked.answered(.opencode, with: reading(.opencode), isEnabled: false)

        XCTAssertNil(asked[.opencode])
        XCTAssertTrue(asked.startAsking(.opencode, isEnabled: true), "the ask is over, so the agent can be asked again")
    }

    func testAnAnswerThatLandsAfterTheAgentWasTurnedBackOnIsKept() {
        var asked = AskedUsage()
        _ = asked.startAsking(.dsh, isEnabled: true)
        asked.switched(.dsh, isEnabled: false)
        asked.switched(.dsh, isEnabled: true)
        asked.answered(.dsh, with: reading(.dsh), isEnabled: true)
        XCTAssertEqual(asked[.dsh], reading(.dsh))
    }

    /// A failed read is a reading like any other: it replaces the last one.
    func testAFailedAnswerReplacesTheLastReading() {
        var asked = AskedUsage()
        _ = asked.startAsking(.agy, isEnabled: true)
        asked.answered(.agy, with: reading(.agy), isEnabled: true)
        _ = asked.startAsking(.agy, isEnabled: true)
        let failed = AgentUsage.unavailable(.agy, reason: "agy usage exited 1", failed: true)
        asked.answered(.agy, with: failed, isEnabled: true)
        XCTAssertEqual(asked[.agy], failed)
    }
}
