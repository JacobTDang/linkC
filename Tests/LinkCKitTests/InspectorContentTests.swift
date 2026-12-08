import XCTest
@testable import LinkCKit

/// What the inspector shows: the selected session's status, context, tasks and repo with every agent's
/// usage, or with no session, every agent's usage and the open tasks.
final class InspectorContentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func facts(id: String = "s1", agent: AgentKind = .claude, tone: SessionRowStatus.Tone = .quiet,
                       state: SessionState = .ready, limited: Bool = false, model: String? = "claude-opus-5-5",
                       activity: String? = nil) -> InspectorContent.SessionFacts {
        InspectorContent.SessionFacts(id: id, title: "Cursor continuation", agent: agent, model: model,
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
                         usage: [UsageRow] = [], cap: AgentLimitStatus? = nil, tasks: [TaskRecord] = [],
                         cards: [AgentCard] = [], repoProblem: String? = nil) -> InspectorContent {
        InspectorContent.session(facts, contextFill: contextFill, cache: cache, usage: usage, cap: cap,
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

    /// The meter lines `rows` make in the overview, which the session's usage must match line for line.
    private func overviewMeters(_ rows: [UsageRow]) -> [InspectorMeter] {
        InspectorContent.overview(usage: rows, tasks: [], now: now).usage
    }

    private func row(_ agent: AgentKind, _ lines: UsageLine...) -> UsageRow {
        UsageRow(agent: agent, lines: lines)
    }

    func testTheUsageIsTitledUsageWhateverTheSessionsAgent() {
        XCTAssertEqual(session(facts()).usageTitle, "usage")
        XCTAssertEqual(session(facts(agent: .codex)).usageTitle, "usage")
    }

    func testTheSessionShowsEveryAgentsUsageInTheOverviewsFormat() {
        let rows = [
            row(.claude, line("5h", "38% · 4h", percent: 38, help: "read 2m ago"), line("wk", "12%", percent: 12)),
            row(.codex, line("5h", "0% · reset", percent: 0)),
            row(.cursor, line(nil, "⊘ limit · retry 15m", tone: .working, help: "usage cap")),
        ]
        let content = session(facts(agent: .claude), usage: rows)
        XCTAssertEqual(content.usage, overviewMeters(rows))
        XCTAssertEqual(content.usage.map(\.label),
                       ["claude 5h", "       wk", "codex  5h", "cursor   "])
    }

    func testTheSessionsAgentLeadsAndTheRestKeepTheOverviewsOrder() {
        let rows = [
            row(.claude, line("5h", "1%", percent: 1)),
            row(.codex, line("5h", "2%", percent: 2)),
            row(.cursor, line("5h", "3%", percent: 3)),
            row(.agy, line("5h", "4%", percent: 4)),
        ]
        let content = session(facts(agent: .cursor), usage: rows)
        XCTAssertEqual(content.usage.map(\.text), ["3%", "1%", "2%", "4%"])
        XCTAssertEqual(content.usage.map(\.label), ["cursor 5h", "claude 5h", "codex  5h", "agy    5h"])
    }

    func testAnAgentWithNoRowStaysOutOfTheSessionsUsage() {
        let rows = [row(.claude, line("5h", "1%", percent: 1))]
        let content = session(facts(agent: .codex), usage: rows)
        XCTAssertEqual(content.usage.map(\.label), ["claude 5h"], "codex has nothing to show, here as in the overview")
    }

    func testTheNameColumnIsAsWideAsTheLongestAgentTheSessionShows() {
        let rows = [
            row(.codex, line("5h", "1%", percent: 1)),
            row(.opencode, line(nil, "⊘ limit · retry 2h", tone: .working)),
        ]
        XCTAssertEqual(session(facts(agent: .opencode), usage: rows).usage.map(\.label), ["opencode   ", "codex    5h"])
    }

    func testALiveCapStandsForTheSessionsAgentAndLeadsTheUsage() {
        let cap = AgentLimitStatus(agent: .codex, reason: "usage limit", limitedAt: now - 60,
                                   cooldownExpiresAt: now + 2 * 3600)
        let rows = [
            row(.claude, line("5h", "1%", percent: 1)),
            row(.codex, line("5h", "99%", percent: 99), line("wk", "40%", percent: 40)),
        ]
        let content = session(facts(agent: .codex), usage: rows, cap: cap)
        XCTAssertEqual(content.usage.map(\.label), ["codex    ", "claude 5h"])
        XCTAssertEqual(content.usage.first?.text, "⊘ limit · retry 2h")
        XCTAssertNil(content.usage.first?.percent)
        XCTAssertEqual(content.usage.first?.tone, .working)
        XCTAssertEqual(content.usage.first?.help,
                       "usage limit · seen 1m ago · retry is linkC's own wait, not the provider's reset")
        XCTAssertEqual(content.usage.last?.text, "1%", "the other agents are as the overview has them")
    }

    func testACapAloneIsTheWholeUsageWhenTheSessionsAgentHasNoRow() {
        let cap = AgentLimitStatus(agent: .claude, reason: "usage limit", limitedAt: now - 60,
                                   cooldownExpiresAt: now + 900)
        XCTAssertEqual(session(facts(), cap: cap).usage.map(\.text), ["⊘ limit · retry 15m"])
    }

    /// A wait of days reads in days, as in the overview: never "72h".
    func testACapThatClearsInDaysReadsInDays() {
        let cap = AgentLimitStatus(agent: .claude, reason: "usage limit", limitedAt: now - 60,
                                   cooldownExpiresAt: now + 3 * 86_400)
        XCTAssertEqual(session(facts(), cap: cap).usage.map(\.text), ["⊘ limit · retry 3d"])
    }

    func testAnExpiredCapIsNotShownAndTheAgentsRowStands() {
        let expired = AgentLimitStatus(agent: .claude, reason: "usage limit", limitedAt: now - 7200,
                                       cooldownExpiresAt: now - 60)
        XCTAssertTrue(session(facts(), cap: expired).usage.isEmpty)
        let rows = [row(.claude, line("5h", "40%", percent: 40))]
        XCTAssertEqual(session(facts(), usage: rows, cap: expired).usage.map(\.text), ["40%"])
    }

    /// The rows come from `UsageRows.build`, so the session is checked against what it really writes.
    func testTheSessionShowsWhatBuildWritesForEveryAgent() {
        let claude = AgentUsage(
            agent: .claude,
            windows: [UsageWindow(label: "5h", usedPercent: 0, tokens: nil, resetsAt: nil),
                      UsageWindow(label: "7d", usedPercent: 29, tokens: nil, resetsAt: now + 4 * 86_400)],
            planType: nil, observedAt: now - 120, unavailableReason: nil)
        let codex = AgentUsage(
            agent: .codex,
            windows: [UsageWindow(label: "5h", usedPercent: 12, tokens: nil, resetsAt: now + 3600)],
            planType: nil, observedAt: now - 120, unavailableReason: nil)
        let cursorCap = AgentLimitStatus(agent: .cursor, reason: "usage cap", limitedAt: now - 60,
                                         cooldownExpiresAt: now + 900)
        let usage = UsageRows.build(claude: claude, codex: codex, limits: [.cursor: cursorCap], now: now)

        let content = session(facts(agent: .codex), usage: usage)
        XCTAssertEqual(content.usage.map(\.label), ["codex  5h", "claude 5h", "       wk", "cursor   "])
        XCTAssertEqual(content.usage.map(\.text), ["12% · 1h", "0%", "29% · 4d", "⊘ limit · retry 15m"])
    }

    func testNoUsageRowsAndNoCapIsNoUsage() {
        XCTAssertTrue(session(facts()).usage.isEmpty)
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
            usage: [],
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

    private func line(_ window: String?, _ text: String, percent: Int? = nil, tone: TUITone? = nil,
                      isStale: Bool = false, help: String = "") -> UsageLine {
        UsageLine(window: window, percent: percent, text: text, tone: tone, isStale: isStale, help: help)
    }

    func testTheOverviewListsEveryAgentsUsageThenOpenTasks() {
        let usage: [UsageRow] = [
            UsageRow(agent: .claude, lines: [line("5h", "5% · 4h", percent: 5, help: "read 2m ago")]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [
            .init(task: task("a", assignee: "w1", prompt: "bump deps", to: .codex, minutesAgo: 1), project: "rars-mcp"),
            .init(task: task("b", state: .done), project: "linkC"),
        ], now: now)
        XCTAssertNil(content.header)
        XCTAssertNil(content.context)
        XCTAssertEqual(content.usageTitle, "usage")
        XCTAssertEqual(content.usage.map(\.label), ["claude 5h"])
        XCTAssertEqual(content.usage.map(\.percent), [5])
        XCTAssertEqual(content.usage.map(\.text), ["5% · 4h"])
        XCTAssertEqual(content.usage.map(\.help), ["read 2m ago"])
        XCTAssertEqual(content.tasks.map(\.id), ["a"])
        XCTAssertEqual(content.tasks.first?.detail, "rars-mcp → codex")
        XCTAssertEqual(content.tasksTitle, "tasks 1 open")
        XCTAssertTrue(content.repo.isEmpty)
    }

    func testTheOverviewHasAMeterPerLineWithTheLinesOwnWords() {
        let usage: [UsageRow] = [
            UsageRow(agent: .codex, lines: [
                line("5h", "12% · 2h", percent: 12, help: "a"),
                line("wk", "91% · 2d", percent: 91, tone: .working, isStale: true, help: "b"),
            ]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.percent), [12, 91])
        XCTAssertEqual(content.usage.map(\.text), ["12% · 2h", "91% · 2d"])
        XCTAssertEqual(content.usage.map(\.tone), [nil, .working])
        XCTAssertEqual(content.usage.map(\.isStale), [false, true])
        XCTAssertEqual(content.usage.map(\.help), ["a", "b"])
    }

    func testTheOverviewLabelsFormAlignedColumns() {
        let usage: [UsageRow] = [
            UsageRow(agent: .claude, lines: [line("5h", "0%", percent: 0), line("wk", "29% · 4d", percent: 29)]),
            UsageRow(agent: .codex, lines: [line("5h", "0% · reset", percent: 0), line("wk", "0% · reset", percent: 0)]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["claude 5h", "       wk", "codex  5h", "       wk"])
    }

    func testTheNameColumnIsAsWideAsTheLongestAgentShown() {
        let usage: [UsageRow] = [
            UsageRow(agent: .codex, lines: [line("5h", "1%", percent: 1)]),
            UsageRow(agent: .opencode, lines: [line(nil, "⊘ limit · retry 2h", tone: .working)]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["codex    5h", "opencode   "],
                       "a line with no window gets spaces in the window column")
    }

    func testTheWindowColumnIsAsWideAsTheLongestWindowShown() {
        let usage: [UsageRow] = [
            UsageRow(agent: .codex, lines: [line("5h", "1%", percent: 1), line("60m", "2%", percent: 2)]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["codex 5h ", "      60m"])
    }

    func testAnAgentWithoutWindowsShowsItsNameOnTheFirstAndOnlyLine() {
        let usage: [UsageRow] = [
            UsageRow(agent: .codex, lines: [line(nil, "× can't read usage", tone: .error, help: "why")]),
        ]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["codex   "])
        XCTAssertEqual(content.usage.map(\.tone), [.error])
        XCTAssertEqual(content.usage.map(\.help), ["why"])
        XCTAssertEqual(content.usage.map(\.percent), [nil])
    }

    func testTheOverviewWithNoRowsHasNoUsage() {
        XCTAssertTrue(InspectorContent.overview(usage: [], tasks: [], now: now).usage.isEmpty)
    }

    /// The rows come from `UsageRows.build`, so the overview is checked against what it really writes.
    func testTheOverviewShowsWhatBuildWrites() {
        let claude = AgentUsage(
            agent: .claude,
            windows: [UsageWindow(label: "5h", usedPercent: 0, tokens: nil, resetsAt: nil),
                      UsageWindow(label: "7d", usedPercent: 29, tokens: nil, resetsAt: now + 4 * 86_400)],
            planType: nil, observedAt: now - 120, unavailableReason: nil)
        let codex = AgentUsage(
            agent: .codex,
            windows: [UsageWindow(label: "5h", usedPercent: 12, tokens: nil, resetsAt: now - 3600),
                      UsageWindow(label: "7d", usedPercent: 91, tokens: nil, resetsAt: now - 60)],
            planType: "pro", observedAt: now - 3 * 86_400, unavailableReason: nil)
        let cursorCap = AgentLimitStatus(agent: .cursor, reason: "usage cap", limitedAt: now - 60,
                                         cooldownExpiresAt: now + 900)
        let usage = UsageRows.build(claude: claude, codex: codex, limits: [.cursor: cursorCap], now: now)

        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["claude 5h", "       wk", "codex  5h", "       wk", "cursor   "])
        XCTAssertEqual(content.usage.map(\.text),
                       ["0%", "29% · 4d", "0% · reset", "0% · reset", "⊘ limit · retry 15m"])
        XCTAssertEqual(content.usage.map(\.percent), [0, 29, 0, 0, nil])
    }

    /// agy, dsh and OpenCode come through `UsageRows.build` into the overview: dsh and agy as meters, OpenCode as a
    /// line of words with no meter, its window column blank.
    func testTheOverviewShowsTheAskedAgentsAndOpenCodesLineHasNoMeter() {
        let agy = AgentUsage(
            agent: .agy, windows: [UsageWindow(label: "5h", usedPercent: 0, tokens: nil, resetsAt: now + 5 * 3600),
                                   UsageWindow(label: "7d", usedPercent: 6, tokens: nil, resetsAt: now + 5 * 86_400)],
            planType: "Gemini Models", observedAt: now - 60, unavailableReason: nil)
        let dsh = AgentUsage(
            agent: .dsh, windows: [UsageWindow(label: "day", usedPercent: 3.2, tokens: nil, resetsAt: now + 13 * 3600,
                                               requests: 32, requestLimit: 1000)],
            planType: "1000 free requests/day", observedAt: now - 60, unavailableReason: nil)
        let opencode = AgentUsage(
            agent: .opencode, windows: [UsageWindow(label: "today", usedPercent: nil, tokens: nil, resetsAt: nil, requests: 4)],
            planType: "OpenCode publishes no quota", observedAt: now - 60, unavailableReason: nil)
        let usage = UsageRows.build(claude: nil, codex: nil, agy: agy, dsh: dsh, opencode: opencode, limits: [:], now: now)

        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["opencode    ", "dsh      day", "agy      5h ", "         wk "])
        XCTAssertEqual(content.usage.map(\.text), ["today 4 requests", "3% · 13h", "0% · 5h", "6% · 5d"])
        XCTAssertEqual(content.usage.map(\.percent), [nil, 3, 0, 6])
        XCTAssertEqual(content.usage.first?.help, "OpenCode publishes no quota · read 1m ago")
    }

    /// agy with two groups tags its windows with the group, and the window column widens to the longest tag so every
    /// row's meters still start in the same place.
    func testGroupTaggedWindowsKeepTheMeterColumnAligned() {
        let agy = AgentUsage(
            agent: .agy,
            windows: [UsageWindow(label: "5h", usedPercent: 0, tokens: nil, resetsAt: now + 5 * 3600, group: "Gemini Models"),
                      UsageWindow(label: "7d", usedPercent: 6, tokens: nil, resetsAt: now + 5 * 86_400, group: "Gemini Models"),
                      UsageWindow(label: "5h", usedPercent: 25, tokens: nil, resetsAt: now + 2 * 3600, group: "Claude Models"),
                      UsageWindow(label: "7d", usedPercent: 50, tokens: nil, resetsAt: now + 4 * 86_400, group: "Claude Models")],
            planType: "Gemini Models, Claude Models", observedAt: now - 60, unavailableReason: nil)
        let dsh = AgentUsage(
            agent: .dsh, windows: [UsageWindow(label: "day", usedPercent: 3.2, tokens: nil, resetsAt: now + 13 * 3600,
                                               requests: 32, requestLimit: 1000)],
            planType: "1000 free requests/day", observedAt: now - 60, unavailableReason: nil)
        let usage = UsageRows.build(claude: nil, codex: nil, agy: agy, dsh: dsh, limits: [:], now: now)

        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(content.usage.map(\.label), ["dsh day      ", "agy gemini 5h", "    gemini wk",
                                                    "    claude 5h", "    claude wk"])
        XCTAssertEqual(Set(content.usage.map(\.label.count)), [13], "every label is as wide as the longest")
    }

    /// What the agent CLI's status line sends when only the weekly window is known, from its body to
    /// the overview: one line, labelled by the agent and the window, with the wait in days.
    func testAWeeklyOnlyStatusBodyIsOneLineInTheOverview() throws {
        let body = Data(#"{"rate_limits":{"seven_day":{"used_percentage":29,"resets_at":\#(Int(now.timeIntervalSince1970) + 4 * 86_400)}}}"#.utf8)
        let claude = try XCTUnwrap(try ClaudeRateLimits.decode(body, receivedAt: now - 120))

        let usage = UsageRows.build(claude: claude, codex: nil, limits: [:], now: now)
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)

        XCTAssertEqual(content.usage.map(\.label), ["claude wk"])
        XCTAssertEqual(content.usage.map(\.text), ["29% · 4d"])
        XCTAssertEqual(content.usage.map(\.percent), [29])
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
        let content = InspectorContent.overview(usage: [], tasks: [], now: now)
        XCTAssertNil(content.repoProblem)
    }
}
