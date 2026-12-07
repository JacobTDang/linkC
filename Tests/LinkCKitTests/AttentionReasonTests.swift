import XCTest
@testable import LinkCKit

/// The plain line that says why a session is on the attention list, shown when its item is clicked.
final class AttentionReasonTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func limit(_ agent: AgentKind, reason: String, retryIn seconds: TimeInterval = 14 * 60 + 10) -> AgentLimitStatus {
        AgentLimitStatus(agent: agent, reason: reason, limitedAt: now - 60, cooldownExpiresAt: now + seconds)
    }

    private func reading(five: Double, seven: Double) -> AgentUsage {
        AgentUsage(
            agent: .claude,
            windows: [
                UsageWindow(label: "5h", usedPercent: five, tokens: nil, resetsAt: now + 3600),
                UsageWindow(label: "7d", usedPercent: seven, tokens: nil, resetsAt: now + 86400),
            ],
            planType: nil, observedAt: now - 20, unavailableReason: nil)
    }

    private func line(_ agent: AgentKind, _ state: SessionState, limit: AgentLimitStatus? = nil, usage: AgentUsage? = nil) -> String? {
        AttentionReason.line(agent: agent, state: state, limit: limit, usage: usage, now: now)
    }

    // MARK: - A limit

    func testALimitNamesTheAgentTheRuleThatMatchedAndWhenItCanRetry() {
        XCTAssertEqual(
            line(.codex, .error, limit: limit(.codex, reason: "Rate limit exceeded")),
            "Codex is rate limited: it matched 'Rate limit exceeded'. It can retry in 14m.")
    }

    func testAClaudeLimitWithItsStatusLineAtTheLimitSaysSo() {
        XCTAssertEqual(
            line(.claude, .error, limit: limit(.claude, reason: "usage or session limit reached"),
                 usage: reading(five: 100, seven: 40)),
            "Claude Code is rate limited: status line at 100% of 5h. It can retry in 14m.")
    }

    func testAClaudeLimitWithNoReadingNamesTheRule() {
        XCTAssertEqual(
            line(.claude, .error, limit: limit(.claude, reason: "usage or session limit reached")),
            "Claude Code is rate limited: it matched 'usage or session limit reached'. It can retry in 14m.")
    }

    /// A reading under its limit does not explain a limit: the rule that matched is all there is to say.
    func testAClaudeLimitWithAReadingUnderItNamesTheRule() {
        XCTAssertEqual(
            line(.claude, .error, limit: limit(.claude, reason: "Rate limit reached"), usage: reading(five: 30, seven: 96)),
            "Claude Code is rate limited: it matched 'Rate limit reached'. It can retry in 14m.")
    }

    func testTheRetryWordsFollowTheCooldown() {
        let hours = line(.codex, .error, limit: limit(.codex, reason: "quota exceeded", retryIn: 2 * 3600 + 5))
        XCTAssertEqual(hours, "Codex is rate limited: it matched 'quota exceeded'. It can retry in 2h.")
    }

    // MARK: - Every other kind of item

    func testAnErrorWithNoLimitSaysItStopped() {
        XCTAssertEqual(line(.codex, .error), "Codex stopped on an error.")
    }

    func testAPermissionPromptSaysSo() {
        XCTAssertEqual(line(.claude, .waitingPermission), "Claude Code is waiting for you to answer a permission prompt.")
    }

    func testAFinishedTurnSaysSo() {
        XCTAssertEqual(line(.codex, .finished), "Codex finished its turn and is waiting for you.")
        XCTAssertEqual(line(.codex, .waitingIdle), "Codex finished its turn and is waiting for you.")
    }

    func testAStateThatNeedsNothingHasNoReason() {
        for state in [SessionState.starting, .ready, .working, .ended] {
            XCTAssertNil(line(.codex, state), "\(state)")
        }
    }

    func testATerminalAgentWaitingSaysSo() {
        XCTAssertEqual(AttentionReason.terminalLine(agent: .claude), "Claude Code is waiting for you in this terminal.")
    }
}
