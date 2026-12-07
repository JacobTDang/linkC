import XCTest
@testable import LinkCKit

/// A Claude screen that quotes another CLI's limit error is not Claude hitting a limit. Claude's own
/// status-line figures (`claudeUsage`) decide: a current reading with no window spent refutes the
/// screen, a spent window confirms it, and without a current reading the screen stands.
///
/// Banner phrases are joined from words here so that reading or printing this file never puts a
/// live limit banner on a terminal linkC is watching.
final class ClaudeLimitReadingTests: XCTestCase {
    private var workspace: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-claude-reading-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workspace)
        try super.tearDownWithError()
    }

    /// The line another CLI printed into a working Claude session's tool output.
    private var quotedError: String {
        "Error: Free " + ["usage", "limit", "reached"].joined(separator: " ") + ". Connect a provider…"
    }

    private func reading(five: Double, seven: Double, age: TimeInterval = 20) -> AgentUsage {
        AgentUsage(
            agent: .claude,
            windows: [
                UsageWindow(label: "5h", usedPercent: five, tokens: nil, resetsAt: Date().addingTimeInterval(3 * 3600)),
                UsageWindow(label: "7d", usedPercent: seven, tokens: nil, resetsAt: Date().addingTimeInterval(2 * 86400)),
            ],
            planType: nil, observedAt: Date().addingTimeInterval(-age), unavailableReason: nil)
    }

    /// One Claude session on a terminal that was never given a process, its screen showing the quoted error.
    @MainActor
    private func makeSession(agent: AgentKind = .claude) -> (AppCoordinator, TerminalSession, String) {
        let coordinator = AppCoordinator(workspaceDir: workspace)
        let id = "S1"
        _ = coordinator.store.create(cwd: workspace.path, title: id, id: id, agentKind: agent)
        coordinator.store.updateState(id: id, to: .ready)
        let term = coordinator.terminals.makeSession(id: id, cwd: workspace.path, title: id, agentKind: agent)
        term.terminalView.getTerminal().resize(cols: 120, rows: ScreenFixture.height)
        term.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        term.terminalView.feed(text: "\r\n⏺ Bash(opencode run hello)\r\n  ⎿  \(quotedError)")
        return (coordinator, term, id)
    }

    // MARK: - A screen match against the reading

    @MainActor
    func testTheQuotedLineWithAFreshReadingUnderItsLimitIsNoLimit() throws {
        let (coordinator, _, id) = makeSession()
        defer { coordinator.shutdown() }
        coordinator.claudeUsage = reading(five: 30, seven: 96)

        for _ in 0..<3 { coordinator.sampleAgentStates() }

        XCTAssertNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude), "weekly 96% is not a limit")
        XCTAssertNotEqual(coordinator.store.session(id: id)?.state, .error)
    }

    @MainActor
    func testTheSameLineWithAReadingAtOneHundredIsALimit() throws {
        let (coordinator, _, id) = makeSession()
        defer { coordinator.shutdown() }
        coordinator.claudeUsage = reading(five: 100, seven: 40)

        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .error)
    }

    @MainActor
    func testWithNoReadingTheScreenStillCounts() throws {
        let (coordinator, _, id) = makeSession()
        defer { coordinator.shutdown() }
        XCTAssertNil(coordinator.claudeUsage)

        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .error)
    }

    @MainActor
    func testWithAStaleReadingTheScreenStillCounts() throws {
        let (coordinator, _, _) = makeSession()
        defer { coordinator.shutdown() }
        coordinator.claudeUsage = reading(five: 30, seven: 96, age: AgentUsage.staleAfter + 60)

        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
    }

    /// Claude's figures say nothing about another agent's banner.
    @MainActor
    func testAnotherAgentsBannerIgnoresClaudesReading() throws {
        let (coordinator, term, _) = makeSession(agent: .codex)
        defer { coordinator.shutdown() }
        term.terminalView.feed(text: "\r\n" + ["Rate", "limit", "exceeded"].joined(separator: " "))
        coordinator.claudeUsage = reading(five: 30, seven: 96)

        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .codex))
    }

    /// The banner can be on screen a moment before the status line says so. The screen has not
    /// changed when the reading does, and the reading is what makes it a limit.
    @MainActor
    func testARealBannerIsFoundWhenTheReadingCatchesUpToAnUnchangedScreen() throws {
        let (coordinator, _, id) = makeSession()
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: workspace.path)
        coordinator.claudeUsage = reading(five: 96, seven: 40)
        coordinator.sampleAgentStates()
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude), "the reading said 96% when the banner appeared")

        coordinator.claudeUsage = reading(five: 100, seven: 40, age: 1)
        coordinator.sampleAgentStates()

        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .error)
    }

    // MARK: - A limit already recorded

    /// Records a Claude limit from the screen, with no reading to refute it.
    @MainActor
    private func recordFromScreen(_ coordinator: AppCoordinator) throws -> AgentLimitStatus {
        coordinator.sampleAgentStates()
        return try XCTUnwrap(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
    }

    @MainActor
    func testARecordedLimitClearsOnceAFreshReadingSaysNothingIsAtItsLimit() throws {
        let (coordinator, _, id) = makeSession()
        defer { coordinator.shutdown() }
        _ = try recordFromScreen(coordinator)
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .error)

        coordinator.claudeUsage = reading(five: 30, seven: 96, age: 0)
        coordinator.sampleAgentStates()

        XCTAssertNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude), "the false limit is gone")
        XCTAssertNotEqual(coordinator.store.session(id: id)?.state, .error, "and the session is no longer held in error")
    }

    @MainActor
    func testARecordedLimitStaysWhileTheReadingSaysAWindowIsSpent() throws {
        let (coordinator, _, _) = makeSession()
        defer { coordinator.shutdown() }
        _ = try recordFromScreen(coordinator)

        coordinator.claudeUsage = reading(five: 100, seven: 40, age: 0)
        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
    }

    @MainActor
    func testARecordedLimitStaysWhenTheReadingIsStale() throws {
        let (coordinator, _, _) = makeSession()
        defer { coordinator.shutdown() }
        _ = try recordFromScreen(coordinator)

        coordinator.claudeUsage = reading(five: 30, seven: 96, age: AgentUsage.staleAfter + 60)
        coordinator.sampleAgentStates()

        XCTAssertNotNil(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .claude))
    }

    /// A reading taken before the limit was recorded says nothing about what happened after it.
    @MainActor
    func testARecordedLimitIsNotClearedByAReadingTakenBeforeIt() throws {
        let (coordinator, _, _) = makeSession()
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: workspace.path)
        let recorded = try recordFromScreen(coordinator)
        var older = reading(five: 30, seven: 96)
        older = AgentUsage(agent: .claude, windows: older.windows, planType: nil,
                           observedAt: recorded.limitedAt.addingTimeInterval(-5), unavailableReason: nil)

        coordinator.claudeUsage = older
        coordinator.sampleAgentStates()

        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))
    }

    @MainActor
    func testAnotherAgentsLimitIsNotClearedByClaudesReading() throws {
        let (coordinator, _, _) = makeSession()
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: workspace.path)
        try inbox.recordLimit(agent: .codex, reason: "Rate limit exceeded", cooldown: 3600)

        coordinator.claudeUsage = reading(five: 30, seven: 96, age: 0)
        coordinator.sampleAgentStates()

        XCTAssertNotNil(try inbox.isAgentLimited(agent: .codex))
    }
}
