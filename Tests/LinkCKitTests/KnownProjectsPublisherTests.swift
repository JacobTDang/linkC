import XCTest
@testable import LinkCKit

final class KnownProjectsPublisherTests: XCTestCase {
    func testUnionOfSidebarMCPAndSessionsIsCanonicalSortedWithMappedActivity() throws {
        let a = "/tmp/linkc-pub-a-\(UUID().uuidString)"
        let b = "/tmp/linkc-pub-b-\(UUID().uuidString)"
        let c = "/tmp/linkc-pub-c-\(UUID().uuidString)"
        let sessions = [
            Session(id: "S2", cwd: a, title: "working", state: .working, agentKind: .codex),
            Session(id: "S1", cwd: a, title: "ready", state: .ready, agentKind: .claude),
            Session(id: "S3", cwd: b, title: "starting", state: .starting, agentKind: .claude),
            Session(id: "S4", cwd: b, title: "finished", state: .finished, agentKind: .codex),
            Session(id: "S5", cwd: b, title: "idle-wait", state: .waitingIdle, agentKind: .cursor),
        ]

        let projects = KnownProjectsPublisher.projects(
            sidebar: [b, a],
            mcpFolders: [ProjectPath.canonical(c)],
            sessions: sessions
        )

        XCTAssertEqual(projects.map(\.path), [a, b, c].map(ProjectPath.canonical).sorted())
        let projectA = try XCTUnwrap(projects.first { $0.path == ProjectPath.canonical(a) })
        XCTAssertEqual(projectA.sessions.map(\.id), ["S1", "S2"])
        XCTAssertEqual(projectA.sessions.map(\.activity), [.idle, .busy])
        XCTAssertEqual(projectA.sessions.map(\.agent), ["claude", "codex"])

        let projectB = try XCTUnwrap(projects.first { $0.path == ProjectPath.canonical(b) })
        XCTAssertEqual(projectB.sessions.map(\.id), ["S3", "S4", "S5"])
        XCTAssertEqual(projectB.sessions.map(\.activity), [.starting, .idle, .idle])

        let projectC = try XCTUnwrap(projects.first { $0.path == ProjectPath.canonical(c) })
        XCTAssertTrue(projectC.sessions.isEmpty)
    }

    /// A session whose own turn ended while its subagents still run publishes as busy, and as idle again
    /// once they are gone.
    func testASessionWhoseSubagentsStillRunPublishesBusy() throws {
        let path = "/tmp/linkc-pub-subagents-\(UUID().uuidString)"
        let sessions = [
            Session(id: "S1", cwd: path, title: "finished", state: .finished),
            Session(id: "S2", cwd: path, title: "ready", state: .ready),
            Session(id: "S3", cwd: path, title: "idle-wait", state: .waitingIdle),
            Session(id: "S4", cwd: path, title: "no subagents", state: .finished),
            Session(id: "S5", cwd: path, title: "restored", state: .starting),
        ]
        func published(running: Int) throws -> [KnownProject.OpenSession.Activity] {
            let projects = KnownProjectsPublisher.projects(
                sidebar: [path], mcpFolders: [], sessions: sessions, subagents: { $0.id == "S4" ? 0 : running })
            return try XCTUnwrap(projects.first).sessions.map(\.activity)
        }
        XCTAssertEqual(try published(running: 2), [.busy, .busy, .busy, .idle, .starting])
        XCTAssertEqual(try published(running: 0), [.idle, .idle, .idle, .idle, .starting])
    }

    /// What a panel beside a session needs to show the other sessions: title, state, since when,
    /// model, whether linkC started it for a task, and the action its row reads.
    func testEachSessionCarriesWhatItsRowShows() throws {
        let path = "/tmp/linkc-pub-detail-\(UUID().uuidString)"
        let since = Date(timeIntervalSince1970: 1_790_000_000)
        let sessions = [
            Session(id: "A", cwd: path, title: "Fix glyphs", state: .working, stateChangedAt: since,
                    agentKind: .claude, model: "claude-opus-5-5"),
            Session(id: "B", cwd: path, title: "OpenCode default", state: .waitingPermission, stateChangedAt: since,
                    agentKind: .codex, isWorker: true),
            Session(id: "C", cwd: path, title: "Idle one", state: .finished, stateChangedAt: since, agentKind: .agy),
        ]

        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions,
                                                       action: { "  \($0.title) step  " })

        let open = try XCTUnwrap(projects.first).sessions
        XCTAssertEqual(open.map(\.title), ["Fix glyphs", "OpenCode default", "Idle one"])
        XCTAssertEqual(open.map(\.state), ["working", "waitingPermission", "finished"])
        XCTAssertEqual(open.map(\.since), Array(repeating: "2026-09-21T14:13:20Z", count: 3))
        XCTAssertEqual(open.map(\.model), ["claude-opus-5-5", nil, nil])
        XCTAssertEqual(open.map(\.worker), [false, true, false])
        XCTAssertEqual(open.map(\.action), ["Fix glyphs step", "OpenCode default step", nil])
    }

    /// A terminal an agent runs in is listed as a session, marked so a sender knows it is addressed by its id.
    func testASessionAdoptedFromATerminalIsMarked() throws {
        let path = "/tmp/linkc-pub-adopted-\(UUID().uuidString)"
        let sessions = [
            Session(id: "A-TERMINAL", cwd: path, title: "terminal", state: .ready, agentKind: .claude, adoptedTerminal: true),
            Session(id: "B-LAUNCHED", cwd: path, title: "launched", state: .ready, agentKind: .claude),
        ]

        let open = try XCTUnwrap(KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions).first).sessions

        XCTAssertEqual(open.map(\.id), ["A-TERMINAL", "B-LAUNCHED"])
        XCTAssertEqual(open.map(\.adopted), [true, nil], "only an adopted session carries the mark")
    }

    /// Reading an action reads the session's terminal: one whose state shows none is never asked.
    func testOnlyAWorkingOrPermissionWaitingSessionIsAskedForItsAction() {
        let path = "/tmp/linkc-pub-ask-\(UUID().uuidString)"
        let sessions = SessionState.allCases.filter { $0 != .ended }.map {
            Session(id: $0.rawValue, cwd: path, title: $0.rawValue, state: $0)
        }
        var asked: [String] = []
        _ = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions,
                                           action: { asked.append($0.id); return nil })
        XCTAssertEqual(asked.sorted(), ["waitingPermission", "working"])
    }

    /// A session whose own turn ended can still be running subagents: its row says how many.
    func testEachSessionCarriesItsRunningSubagentCount() throws {
        let path = "/tmp/linkc-pub-subagents-\(UUID().uuidString)"
        let sessions = [
            Session(id: "BUSY", cwd: path, title: "fan-out", state: .finished),
            Session(id: "CALM", cwd: path, title: "quiet", state: .finished),
        ]

        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions,
                                                       subagents: { $0.id == "BUSY" ? 3 : 0 })

        let open = try XCTUnwrap(projects.first).sessions
        XCTAssertEqual(open.map(\.subagents), [3, nil], "none running leaves the field out")
    }

    /// The model a session runs now, where its agent reports one, wins over the one it launched on.
    func testTheLiveModelWinsOverTheLaunchModel() throws {
        let path = "/tmp/linkc-pub-model-\(UUID().uuidString)"
        let sessions = [
            Session(id: "LIVE", cwd: path, title: "switched", state: .ready, agentKind: .claude, model: "claude-sonnet-5-5"),
            Session(id: "LAUNCH", cwd: path, title: "pinned", state: .ready, agentKind: .agy, model: "gemini-3.8-flash-medium"),
        ]

        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions,
                                                       liveModel: { $0.id == "LIVE" ? "Opus 5.5" : nil })

        // Sessions are listed by id: LAUNCH, then LIVE.
        XCTAssertEqual(try XCTUnwrap(projects.first).sessions.map(\.model), ["gemini-3.8-flash-medium", "Opus 5.5"])
    }

    /// A session's own `title` is its folder's name; its row reads the conversation's title, a held
    /// task's, or the agent's numbered name. The row's wins, so two sessions in one folder differ.
    func testTheRowsTitleWinsOverTheFolderName() throws {
        let path = "/tmp/linkc-pub-title-\(UUID().uuidString)"
        let sessions = [
            Session(id: "A", cwd: path, title: "linkC", state: .ready, agentKind: .claude),
            Session(id: "B", cwd: path, title: "linkC", state: .ready, agentKind: .claude),
        ]

        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions,
                                                       title: { ["A": "Fix the glyphs", "B": "Claude 2"][$0.id] })

        XCTAssertEqual(try XCTUnwrap(projects.first).sessions.map(\.title), ["Fix the glyphs", "Claude 2"])
    }

    func testEachSessionCarriesWhenItsPromptCacheGoesCold() throws {
        let path = "/tmp/linkc-pub-cache-\(UUID().uuidString)"
        let sessions = [
            Session(id: "A", cwd: path, title: "exact", state: .finished, agentKind: .claude),
            Session(id: "B", cwd: path, title: "guessed", state: .finished, agentKind: .codex),
            Session(id: "C", cwd: path, title: "unknown", state: .finished, agentKind: .agy),
        ]
        let at = Date(timeIntervalSince1970: 1_790_003_600)

        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions, cache: {
            switch $0.id {
            case "A": CacheExpiry(at: at, isEstimate: false)
            case "B": CacheExpiry(at: at, isEstimate: true)
            default: nil
            }
        })

        let open = try XCTUnwrap(projects.first).sessions
        XCTAssertEqual(open.map(\.cacheExpiresAt), ["2026-09-21T15:13:20Z", "2026-09-21T15:13:20Z", nil])
        XCTAssertEqual(open.map(\.cacheEstimate), [nil, true, nil], "an exact expiry leaves the flag out")
    }

    /// What a session's agent reports first-hand goes on its row: how full its context is.
    func testEachSessionCarriesItsContextUse() throws {
        let path = "/tmp/linkc-pub-context-\(UUID().uuidString)"
        let sessions = [
            Session(id: "S1", cwd: path, title: "full", state: .ready, agentKind: .claude),
            Session(id: "S2", cwd: path, title: "unknown", state: .ready, agentKind: .agy),
        ]

        let projects = KnownProjectsPublisher.projects(
            sidebar: [], mcpFolders: [], sessions: sessions,
            live: { $0.id == "S1" ? SessionLiveDetail(contextPercent: 83) : SessionLiveDetail() })

        let open = try XCTUnwrap(projects.first).sessions
        XCTAssertEqual(open.map(\.contextPercent), [83, nil])
    }

    /// A session at work carries the step its agent reports; one at rest does not, as its action line
    /// does not. Running subagents' names and steps show either way: a session whose own turn ended
    /// can still be running them.
    func testOnlyASessionAtWorkCarriesItsStepButSubagentsShowAtRestToo() throws {
        let path = "/tmp/linkc-pub-step-\(UUID().uuidString)"
        let sessions = [
            Session(id: "S1", cwd: path, title: "busy", state: .working, agentKind: .codex),
            Session(id: "S2", cwd: path, title: "done", state: .finished, agentKind: .codex),
        ]
        let detail = SessionLiveDetail(
            contextPercent: 30, step: "$ swift test",
            subagents: [KnownProject.OpenSession.Subagent(name: "Survey the readers", step: "Reading Foo.swift")])

        let projects = KnownProjectsPublisher.projects(sidebar: [], mcpFolders: [], sessions: sessions, live: { _ in detail })

        let open = try XCTUnwrap(projects.first).sessions
        XCTAssertEqual(open.map(\.subagentSteps?.count), [1, 1])
        XCTAssertEqual(open[0].step, "$ swift test")
        XCTAssertEqual(open[0].subagentSteps, [KnownProject.OpenSession.Subagent(name: "Survey the readers", step: "Reading Foo.swift")])
        XCTAssertNil(open[1].step)
        XCTAssertEqual(open[1].subagentSteps, [KnownProject.OpenSession.Subagent(name: "Survey the readers", step: "Reading Foo.swift")])
        XCTAssertEqual(open[1].contextPercent, 30, "context use is shown at rest too")
    }

    // MARK: - Plan limits

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// A fresh reading's windows with a percent, rounded, under the agent's name.
    func testAFreshReadingsLimitsArePublishedUnderItsAgent() {
        let codex = AgentUsage(agent: .codex, windows: [
            UsageWindow(label: "5h", usedPercent: 73.6, tokens: nil, resetsAt: now.addingTimeInterval(3600)),
            UsageWindow(label: "7d", usedPercent: 12, tokens: nil, resetsAt: nil),
        ], planType: nil, observedAt: now.addingTimeInterval(-60), unavailableReason: nil)

        XCTAssertEqual(KnownProjectsPublisher.limits(from: [codex], now: now), ["codex": [
            KnownLimit(label: "5h", percent: 74, resets: now.addingTimeInterval(3600).formatted(.iso8601)),
            KnownLimit(label: "7d", percent: 12, resets: nil),
        ]])
    }

    /// Only a figure that is still true is published: no percent, a window that already reset, and a
    /// reading older than an hour say nothing.
    func testOnlyLimitsThatAreStillTrueArePublished() {
        let windows = [
            UsageWindow(label: "tokens", usedPercent: nil, tokens: 1200, resetsAt: nil),
            UsageWindow(label: "5h", usedPercent: 90, tokens: nil, resetsAt: now.addingTimeInterval(-1)),
            UsageWindow(label: "7d", usedPercent: 40, tokens: nil, resetsAt: now.addingTimeInterval(86_400)),
        ]
        let fresh = AgentUsage(agent: .claude, windows: windows, planType: nil,
                               observedAt: now.addingTimeInterval(-60), unavailableReason: nil)
        let stale = AgentUsage(agent: .codex, windows: windows, planType: nil,
                               observedAt: now.addingTimeInterval(-AgentUsage.staleAfter - 1), unavailableReason: nil)
        let unknown = AgentUsage.unavailable(.agy, reason: "no records")

        XCTAssertEqual(KnownProjectsPublisher.limits(from: [fresh, stale, unknown], now: now), ["claude": [
            KnownLimit(label: "7d", percent: 40, resets: now.addingTimeInterval(86_400).formatted(.iso8601)),
        ]])
    }

    /// A percent no window can have is left out and said, never rounded: `Int(1e30)` and `Int(.nan)`
    /// are traps. The windows that are fine are still published.
    func testALimitWithAnImpossiblePercentIsLeftOutAndSaid() {
        let usage = AgentUsage(agent: .codex, windows: [
            UsageWindow(label: "huge", usedPercent: 1e30, tokens: nil, resetsAt: nil),
            UsageWindow(label: "nan", usedPercent: .nan, tokens: nil, resetsAt: nil),
            UsageWindow(label: "negative", usedPercent: -5, tokens: nil, resetsAt: nil),
            UsageWindow(label: "over", usedPercent: 250, tokens: nil, resetsAt: nil),
            UsageWindow(label: "7d", usedPercent: 12, tokens: nil, resetsAt: nil),
        ], planType: nil, observedAt: now.addingTimeInterval(-60), unavailableReason: nil)
        var said: [String] = []

        let limits = KnownProjectsPublisher.limits(from: [usage], now: now, report: { said.append($0) })

        XCTAssertEqual(limits, ["codex": [KnownLimit(label: "7d", percent: 12, resets: nil)]])
        XCTAssertEqual(said.count, 4)
        for label in ["huge", "nan", "negative", "over"] {
            XCTAssertEqual(said.filter { $0.contains("\"\(label)\"") }.count, 1, "\(label) is said once: \(said)")
        }
        XCTAssertTrue(said.allSatisfy { $0.contains("codex") }, "each says whose reading it was: \(said)")
    }

    func testEndedSessionIsLeftOut() {
        let path = "/tmp/linkc-pub-ended-\(UUID().uuidString)"
        let sessions = [
            Session(id: "live", cwd: path, title: "live", state: .ready, agentKind: .claude),
            Session(id: "gone", cwd: path, title: "gone", state: .ended, agentKind: .codex),
        ]
        let projects = KnownProjectsPublisher.projects(sidebar: [path], mcpFolders: [], sessions: sessions)
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects[0].sessions.map(\.id), ["live"])
    }

    func testSidebarPathThatIsAlsoAnMCPFolderAppearsOnce() {
        let path = "/tmp/linkc-pub-dup-\(UUID().uuidString)"
        let canonical = ProjectPath.canonical(path)
        let projects = KnownProjectsPublisher.projects(
            sidebar: [path],
            mcpFolders: [canonical],
            sessions: []
        )
        XCTAssertEqual(projects.map(\.path), [canonical])
    }

    func testPathsAreTheSameUnionAsProjectsWithoutTheSessions() {
        let a = "/tmp/linkc-pub-paths-a-\(UUID().uuidString)"
        let b = "/tmp/linkc-pub-paths-b-\(UUID().uuidString)"
        let c = "/tmp/linkc-pub-paths-c-\(UUID().uuidString)"
        let sessions = [
            Session(id: "S1", cwd: a, title: "live", state: .working, agentKind: .claude),
            Session(id: "S2", cwd: c, title: "gone", state: .ended, agentKind: .codex),
        ]

        let paths = KnownProjectsPublisher.paths(sidebar: [b], mcpFolders: [], sessions: sessions)
        let projects = KnownProjectsPublisher.projects(sidebar: [b], mcpFolders: [], sessions: sessions)

        XCTAssertEqual(paths, Set([a, b].map(ProjectPath.canonical)), "an ended session's folder is not a project")
        XCTAssertEqual(paths, Set(projects.map(\.path)))
    }
}
