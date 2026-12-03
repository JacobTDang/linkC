import XCTest
@testable import LinkCKit

/// What the inspector shows: the selected session's status, context, usage, tasks and repo, or with no
/// session, every agent's usage and the open tasks.
final class InspectorContentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func facts(id: String = "s1", tone: SessionRowStatus.Tone = .quiet, state: SessionState = .ready,
                       limited: Bool = false, model: String? = "claude-opus-5-5",
                       activity: String? = nil) -> InspectorContent.SessionFacts {
        InspectorContent.SessionFacts(id: id, title: "Cursor continuation", agent: .claude, model: model,
                                      project: "linkC", folder: "~/Projects/linkC", state: state, tone: tone,
                                      limited: limited, stateText: "idle 4m", activity: activity)
    }

    private func task(_ id: String, from: String? = nil, assignee: String? = nil, state: TaskState = .started,
                      prompt: String = "write the tests\nwith detail", to: AgentKind = .agy,
                      minutesAgo: Double = 0, finishedMinutesAgo: Double? = nil) -> TaskRecord {
        TaskRecord(id: id, fromAgent: .claude, fromSessionId: from, toAgent: to, assigneeSessionId: assignee,
                   prompt: prompt, state: state, createdAt: now - minutesAgo * 60,
                   finishedAt: finishedMinutesAgo.map { now - $0 * 60 })
    }

    private func session(_ facts: InspectorContent.SessionFacts, contextFill: Double? = nil, cache: String? = nil,
                         limits: [KnownLimit] = [], cap: AgentLimitStatus? = nil, tasks: [TaskRecord] = [],
                         cards: [AgentCard] = [], repoProblem: String? = nil) -> InspectorContent {
        InspectorContent.session(facts, contextFill: contextFill, cache: cache, limits: limits, cap: cap,
                                 tasks: tasks, cards: cards, repoProblem: repoProblem, now: now)
    }

    func testTheHeaderNamesTheSessionAndWhereItRuns() throws {
        let header = try XCTUnwrap(session(facts()).header)
        XCTAssertEqual(header.title, "Cursor continuation")
        XCTAssertEqual(header.status, .idle)
        XCTAssertEqual(header.stateText, "idle 4m")
        XCTAssertEqual(header.line, "linkC · claude · Opus 5.5")
        XCTAssertEqual(header.folder, "~/Projects/linkC")
    }

    func testASessionThatWantsYouSaysSo() throws {
        let header = try XCTUnwrap(session(facts(tone: .attention, state: .waitingPermission)).header)
        XCTAssertEqual(header.status, .needsYou)
        XCTAssertEqual(header.stateText, "needs you")
    }

    func testAHeaderWithoutAModelNamesTheAgentAlone() throws {
        XCTAssertEqual(try XCTUnwrap(session(facts(model: nil)).header).line, "linkC · claude")
    }

    func testTheHeaderSaysWhatTheSessionIsDoing() throws {
        let header = try XCTUnwrap(session(facts(tone: .working, state: .working, activity: "$ swift test")).header)
        XCTAssertEqual(header.doing, "$ swift test")
    }

    func testWhatTheSessionIsDoingIsTrimmed() throws {
        let header = try XCTUnwrap(session(facts(state: .working, activity: "  ▸ Final fix wave \n")).header)
        XCTAssertEqual(header.doing, "▸ Final fix wave")
    }

    func testASessionWaitingOnAPermissionShowsWhatItAsks() throws {
        let header = try XCTUnwrap(session(facts(state: .waitingPermission, activity: "Run swift test?")).header)
        XCTAssertEqual(header.doing, "Run swift test?")
    }

    func testASessionThatIsNotWorkingShowsNoLineEvenWithAnOldAction() throws {
        for state in SessionState.allCases where state != .working && state != .waitingPermission {
            XCTAssertNil(try XCTUnwrap(session(facts(state: state, activity: "Editing a.swift")).header).doing, "\(state)")
        }
    }

    func testASessionWithNothingToSayItIsDoingShowsNoLine() throws {
        XCTAssertNil(try XCTUnwrap(session(facts(activity: nil)).header).doing)
    }

    func testABlankActivityShowsNoLine() throws {
        XCTAssertNil(try XCTUnwrap(session(facts(state: .working, activity: "")).header).doing)
        XCTAssertNil(try XCTUnwrap(session(facts(state: .working, activity: "  \n\t ")).header).doing)
    }

    // MARK: - How often the inspector re-reads

    func testAWorkingSessionOnScreenIsReadEverySecond() {
        XCTAssertEqual(InspectorContent.refreshInterval(followedState: .working, visible: true), 1)
    }

    func testAnyOtherSessionOnScreenIsReadEveryFifteenSeconds() {
        for state in SessionState.allCases where state != .working {
            XCTAssertEqual(InspectorContent.refreshInterval(followedState: state, visible: true), 15, "\(state)")
        }
        XCTAssertEqual(InspectorContent.refreshInterval(followedState: nil, visible: true), 15,
                       "the overview follows no session")
    }

    func testNothingOnScreenIsReadOnlyHourly() {
        XCTAssertEqual(InspectorContent.refreshInterval(followedState: .working, visible: false), 3600)
        XCTAssertEqual(InspectorContent.refreshInterval(followedState: .ready, visible: false), 3600)
        XCTAssertEqual(InspectorContent.refreshInterval(followedState: nil, visible: false), 3600)
    }

    func testContextIsAMeterThatTurnsAmberPastThreeQuarters() throws {
        let calm = try XCTUnwrap(session(facts(), contextFill: 0.2).context)
        XCTAssertEqual(calm.percent, 20)
        XCTAssertEqual(calm.text, "20%")
        XCTAssertEqual(calm.label, "", "the context header already names it")
        XCTAssertNil(calm.tone)
        XCTAssertEqual(try XCTUnwrap(session(facts(), contextFill: 0.8).context).tone, .working)
        XCTAssertNil(session(facts()).context, "no context reported, no section")
    }

    func testContextIsClampedToTheMeter() throws {
        let over = try XCTUnwrap(session(facts(), contextFill: 1.3).context)
        XCTAssertEqual(over.percent, 100)
        XCTAssertEqual(over.text, "100%")
        XCTAssertEqual(over.tone, .working)
        let under = try XCTUnwrap(session(facts(), contextFill: -0.2).context)
        XCTAssertEqual(under.percent, 0)
        XCTAssertEqual(under.text, "0%")
        XCTAssertNil(under.tone)
    }

    func testANonFiniteContextFillGivesNoSection() {
        XCTAssertNil(session(facts(), contextFill: .nan).context)
        XCTAssertNil(session(facts(), contextFill: .infinity).context)
    }

    func testTheCacheClockIsCarriedThrough() {
        XCTAssertEqual(session(facts(), cache: "◷ 3m").cache, "◷ 3m")
    }

    func testUsageIsTheAgentsWindowsWithTheirResets() {
        let content = session(facts(), limits: [
            KnownLimit(label: "5h", percent: 38, resets: (now + 4 * 3600).formatted(.iso8601)),
            KnownLimit(label: "7d", percent: 12, resets: nil),
        ])
        XCTAssertEqual(content.usageTitle, "usage · claude")
        XCTAssertEqual(content.usage.map(\.label), ["5h", "weekly"])
        XCTAssertEqual(content.usage.map(\.percent), [38, 12])
        XCTAssertEqual(content.usage.map(\.text), ["38% · 4h", "12%"])
    }

    func testAWindowPastSeventyPercentIsAmber() {
        let content = session(facts(), limits: [KnownLimit(label: "5h", percent: 74, resets: nil)])
        XCTAssertEqual(content.usage.first?.tone, .working)
    }

    func testALiveCapLeadsTheUsage() {
        let cap = AgentLimitStatus(agent: .claude, reason: "usage limit", limitedAt: now - 60,
                                   cooldownExpiresAt: now + 2 * 3600)
        let content = session(facts(), limits: [KnownLimit(label: "5h", percent: 100, resets: nil)], cap: cap)
        XCTAssertEqual(content.usage.first?.text, "⊘ limit · retry 2h")
        XCTAssertEqual(content.usage.first?.label, "", "the text already says limit")
        XCTAssertNil(content.usage.first?.percent)
        XCTAssertEqual(content.usage.count, 2)
    }

    func testAWindowWhoseResetHasPassedReadsStaleWithoutAWait() {
        let content = session(facts(), limits: [
            KnownLimit(label: "5h", percent: 61, resets: (now - 600).formatted(.iso8601)),
            KnownLimit(label: "7d", percent: 40, resets: now.formatted(.iso8601)),
            KnownLimit(label: "1h", percent: 20, resets: (now + 3600).formatted(.iso8601)),
            KnownLimit(label: "mo", percent: 10, resets: nil),
        ])
        XCTAssertEqual(content.usage.map(\.isStale), [true, true, false, false])
        XCTAssertEqual(content.usage.map(\.percent), [61, 40, 20, 10])
        XCTAssertEqual(content.usage.map(\.text), ["61%", "40%", "20% · 1h", "10%"])
    }

    func testNoUsageDataSaysSo() {
        let content = session(facts())
        XCTAssertEqual(content.usage.map(\.text), ["— no usage data"])
    }

    func testTasksAreTheOpenOnesThisSessionHoldsOrSentAndTheRecentlyFailed() {
        let content = session(facts(id: "s1"), tasks: [
            task("sent", from: "s1", minutesAgo: 5),
            task("held", assignee: "s1", minutesAgo: 9),
            task("other", from: "s2", assignee: "s3"),
            task("closed", from: "s1", state: .done),
        ])
        XCTAssertEqual(content.tasks.map(\.id), ["held", "sent"])
        XCTAssertEqual(content.tasksTitle, "tasks 2")
        XCTAssertEqual(content.tasks.map(\.title), ["write the tests", "write the tests"])
        XCTAssertEqual(content.tasks.map(\.detail), ["← claude", "→ agy"])
        XCTAssertEqual(content.tasks.map(\.status), [.working, .working])
    }

    func testAFailedTaskFromTheLastDayShowsAsAnError() {
        let content = session(facts(id: "s1"), tasks: [
            task("failed", from: "s1", state: .failed, minutesAgo: 120, finishedMinutesAgo: 60),
            task("expired", assignee: "s1", state: .expired, minutesAgo: 30),
            task("open", from: "s1", minutesAgo: 5),
        ])
        XCTAssertEqual(content.tasks.map(\.id), ["failed", "expired", "open"])
        XCTAssertEqual(content.tasks.map(\.status), [.error, .error, .working])
        XCTAssertEqual(content.tasksTitle, "tasks 3")
    }

    func testOldFailuresAndCancelledTasksStayOut() {
        let content = session(facts(id: "s1"), tasks: [
            task("stale-fail", from: "s1", state: .failed, minutesAgo: 3 * 24 * 60, finishedMinutesAgo: 2 * 24 * 60),
            task("never-finished", from: "s1", state: .expired, minutesAgo: 2 * 24 * 60),
            task("cancelled", from: "s1", state: .cancelled, minutesAgo: 10, finishedMinutesAgo: 5),
            task("done", from: "s1", state: .done, minutesAgo: 10, finishedMinutesAgo: 5),
        ])
        XCTAssertTrue(content.tasks.isEmpty)
        XCTAssertEqual(content.tasksTitle, "tasks 0")
    }

    func testAFailureCountsFromWhenItFinishedNotWhenItWasSent() {
        let content = session(facts(id: "s1"), tasks: [
            task("long-run", from: "s1", state: .failed, minutesAgo: 3 * 24 * 60, finishedMinutesAgo: 10),
        ])
        XCTAssertEqual(content.tasks.map(\.id), ["long-run"])
    }

    func testTheOverviewKeepsOnlyOpenTasks() {
        let content = InspectorContent.overview(
            usage: UsageRows.Result(rows: [], unknown: [], headline: ""),
            tasks: [.init(task: task("f", state: .failed, minutesAgo: 10, finishedMinutesAgo: 5), project: "linkC")],
            now: now)
        XCTAssertTrue(content.tasks.isEmpty)
        XCTAssertEqual(content.tasksTitle, "tasks 0 open")
    }

    func testATaskOpensTheOtherSide() {
        let content = session(facts(id: "s1"), tasks: [task("sent", from: "s1", assignee: "w1"), task("held", from: "d1", assignee: "s1")])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: content.tasks.map { ($0.id, $0.openId) }),
                       ["sent": "w1", "held": "d1"])
    }

    func testTheOverviewListsEveryAgentsUsageThenOpenTasks() {
        let usage = UsageRows.Result(
            rows: [UsageRow(agent: .claude, text: "5% · resets 4h", isCoral: false, isStale: false, help: "", percent: 5)],
            unknown: [UnknownUsage(agent: .agy, reason: "agy keeps its quota on the server")],
            headline: "5%")
        let content = InspectorContent.overview(usage: usage, tasks: [
            .init(task: task("a", assignee: "w1", prompt: "bump deps", to: .codex, minutesAgo: 1), project: "rars-mcp"),
            .init(task: task("b", state: .done), project: "linkC"),
        ], now: now)
        XCTAssertNil(content.header)
        XCTAssertNil(content.context)
        XCTAssertEqual(content.usageTitle, "usage")
        XCTAssertEqual(content.usage.map(\.label), ["claude", "agy"])
        XCTAssertEqual(content.usage.map(\.percent), [5, nil])
        XCTAssertEqual(content.usage.map(\.text), ["5% · resets 4h", "— no usage data"])
        XCTAssertEqual(content.usage.last?.help, "agy keeps its quota on the server")
        XCTAssertEqual(content.tasks.map(\.id), ["a"])
        XCTAssertEqual(content.tasks.first?.detail, "rars-mcp → codex")
        XCTAssertEqual(content.tasksTitle, "tasks 1 open")
        XCTAssertTrue(content.repo.isEmpty)
    }

    /// The overview says a limit the way the session view does, whatever kind of limit it is: a cap linkC
    /// watched, an agy pool's cap, or a full window. The rows come from `UsageRows.build`, so the text
    /// parsed here is the text it really writes. The row's own text (and so its hover) stays in `UsageRows`.
    func testTheOverviewReadsALimitLikeTheSessionDoes() {
        let cursorCap = AgentLimitStatus(agent: .cursor, reason: "usage cap", limitedAt: now - 60,
                                         cooldownExpiresAt: now + 900)
        let agyCap = AgentLimitStatus(agent: .agy, reason: "quota exceeded", limitedAt: now - 60,
                                      cooldownExpiresAt: now + 3600, pool: "gemini")
        let fullWeek = AgentUsage(
            agent: .codex,
            windows: [UsageWindow(label: "7d", usedPercent: 100, tokens: nil, resetsAt: now + 3 * 86_400)],
            planType: nil, observedAt: now - 120, unavailableReason: nil)
        let usage = UsageRows.build(claude: nil, codex: fullWeek, limits: [.cursor: cursorCap, .agy: agyCap], now: now)
        XCTAssertEqual(usage.rows.map(\.text),
                       ["weekly limit hit · resets 3d", "limit hit · retry 15m", "Gemini limit hit · retry 1h"],
                       "the source text this test starts from")

        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        let limits = content.usage.filter { $0.tone == .working }
        XCTAssertEqual(limits.map(\.label), ["codex", "cursor", "agy"])
        XCTAssertEqual(limits.map(\.text), ["⊘ limit · retry 3d", "⊘ limit · retry 15m", "⊘ limit · retry 1h"])
        XCTAssertEqual(limits.map(\.percent), [100, nil, nil], "a full window keeps its full meter")
        XCTAssertEqual(limits.map(\.help), usage.rows.map(\.help), "the hover stays the source's")
    }

    func testTheOverviewLeavesAnOrdinaryRowAndAMissingRetryAlone() {
        let usage = UsageRows.Result(
            rows: [UsageRow(agent: .claude, text: "92% · resets 4h", isCoral: true, isStale: false, help: "", percent: 92),
                   UsageRow(agent: .codex, text: "weekly limit hit", isCoral: true, isStale: false, help: "", percent: 100)],
            unknown: [], headline: "limit hit")
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.text), ["92% · resets 4h", "⊘ limit"],
                       "a high figure is not a limit; a limit with no time says only that")
    }

    func testRepoRowsComeFromTheCardsInTheirOrder() throws {
        let sessions = [
            KnownProject.OpenSession(id: "a", agent: "agy", activity: .busy, title: "agy", state: "working", model: "gemini-4"),
            KnownProject.OpenSession(id: "b", agent: "claude", activity: .idle, title: "Cursor continuation", state: "waitingPermission"),
        ]
        let column = AgentsColumn.build(projects: [KnownProject(path: "/r", sessions: sessions)],
                                        roots: ["/r": .repo("/r")], selectedId: "b")
        let content = session(facts(id: "b"), cards: column.cards)
        XCTAssertEqual(content.repo.map(\.id), ["b", "a"])
        XCTAssertEqual(content.repo.map(\.status), [.needsYou, .working])
        XCTAssertEqual(content.repo.map(\.isSelected), [true, false])
        XCTAssertEqual(content.repo.last?.detail, "gemini-4")
    }

    func testARepoProblemIsCarriedSoTheInspectorCanSayIt() {
        XCTAssertEqual(session(facts(), repoProblem: "git cannot read the repo of /r").repoProblem,
                       "git cannot read the repo of /r")
        XCTAssertNil(session(facts()).repoProblem)
    }

    func testTheOverviewHasNoRepoProblem() {
        let content = InspectorContent.overview(
            usage: UsageRows.Result(rows: [], unknown: [], headline: ""), tasks: [], now: now)
        XCTAssertNil(content.repoProblem)
    }
}
