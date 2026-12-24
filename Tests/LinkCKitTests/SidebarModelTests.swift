import XCTest
@testable import LinkCKit

final class SidebarModelTests: XCTestCase {
    private func input(
        _ id: String, cwd: String, agent: AgentKind = .claude, tone: SessionRowStatus.Tone = .quiet
    ) -> SidebarModel.Input {
        SidebarModel.Input(
            session: Session(id: id, cwd: cwd, title: URL(fileURLWithPath: cwd).lastPathComponent, agentKind: agent),
            title: "title-\(id)",
            status: SessionRowStatus(text: "text-\(id)", tone: tone))
    }

    private func build(
        _ inputs: [SidebarModel.Input], shells: [ShellRow] = [], filed: [String: String] = [:], order: [String] = [], overrides: [String: Bool] = [:], selected: String? = nil,
        labels: [String: SessionRole] = [:]
    ) -> [SidebarProject] {
        SidebarModel.projects(inputs: inputs, shells: shells, filed: filed, order: order, expandOverrides: overrides, selectedId: selected,
                              labels: labels).projects
    }

    func testARowSaysWhatItsSessionIsAndWhetherTheUserLabelledIt() {
        let manager = SidebarModel.Input(
            session: Session(id: "2", cwd: "/p/a", title: "a", isWorker: true,
                             origin: SessionOrigin(role: .manager, taskId: "T", parentSessionId: "1", homeProject: nil)),
            title: "title-2", status: SessionRowStatus(text: "", tone: .quiet))
        let rows = build([input("1", cwd: "/p/a"), manager, input("3", cwd: "/p/b")], labels: ["1": .orchestrator]).flatMap(\.sessions)
        XCTAssertEqual(rows.map(\.role), [.orchestrator, .manager, nil])
        XCTAssertEqual(rows.map(\.label), [.orchestrator, nil, nil], "only the user's own label can be taken off")
    }

    func testProjectsFollowTheStoredOrderAndUnknownOnesComeLastInOpenedOrder() {
        let projects = build(
            [input("1", cwd: "/p/b"), input("2", cwd: "/p/x"), input("3", cwd: "/p/a"), input("4", cwd: "/p/y")],
            order: ["/p/a", "/p/b"])
        XCTAssertEqual(projects.map(\.path), ["/p/a", "/p/b", "/p/x", "/p/y"])
        XCTAssertEqual(projects.map(\.name), ["a", "b", "x", "y"])
    }

    func testSessionsStayInOpenedOrderWithTheirTitlesAndStatuses() {
        let projects = build([input("1", cwd: "/p/a", agent: .agy), input("2", cwd: "/p/b"), input("3", cwd: "/p/a")])
        let a = projects.first { $0.path == "/p/a" }!
        XCTAssertEqual(a.sessions.map(\.id), ["1", "3"])
        XCTAssertEqual(a.sessions[0], SidebarSessionRow(
            id: "1", agentKind: .agy, title: "title-1", status: SessionRowStatus(text: "text-1", tone: .quiet),
            state: .starting))
    }

    func testOneSessionsDotFollowsTheSameRule() {
        func dot(_ tone: SessionRowStatus.Tone) -> ProjectDot {
            SidebarModel.dot(status: SessionRowStatus(text: "", tone: tone))
        }
        XCTAssertEqual(dot(.attention), .attention)
        XCTAssertEqual(dot(.error), .attention)
        XCTAssertEqual(dot(.working), .working)
        XCTAssertEqual(dot(.quiet), .none)
    }

    func testTheDotIsCoralOverTealOverNone() {
        func dot(_ inputs: [SidebarModel.Input]) -> ProjectDot { build(inputs)[0].dot }
        XCTAssertEqual(dot([input("1", cwd: "/p", tone: .working), input("2", cwd: "/p", tone: .attention)]), .attention)
        XCTAssertEqual(dot([input("1", cwd: "/p", tone: .error)]), .attention)
        XCTAssertEqual(dot([input("1", cwd: "/p", tone: .working)]), .working)
        XCTAssertEqual(dot([input("1", cwd: "/p")]), .none)
    }

    func testTheSelectedSessionsProjectIsOpenUnlessTheUserCollapsedIt() {
        let held = build([input("1", cwd: "/p/a")], selected: "1")
        XCTAssertTrue(held[0].isExpanded, "no override: the project holding the open terminal is open")

        let collapsed = build([input("1", cwd: "/p/a")], overrides: ["/p/a": false], selected: "1")
        XCTAssertFalse(collapsed[0].isExpanded, "a manual collapse sticks even while it holds the terminal")
    }

    func testOtherwiseTheOverrideDecidesAndTheDefaultIsCollapsed() {
        let projects = build(
            [input("1", cwd: "/p/a"), input("2", cwd: "/p/b"), input("3", cwd: "/p/c")],
            overrides: ["/p/a": true, "/p/b": false])
        XCTAssertEqual(projects.map(\.isExpanded), [true, false, false])
    }

    func testADuplicateSessionIdShowsTwiceInsteadOfTrapping() {
        let projects = build([input("1", cwd: "/p/a"), input("1", cwd: "/p/a")])
        XCTAssertEqual(projects[0].sessions.map(\.id), ["1", "1"])
    }

    func testAnOrderEntryWithNoLiveSessionMakesNoRow() {
        let projects = build([input("1", cwd: "/p/a")], order: ["/p/gone", "/p/a"])
        XCTAssertEqual(projects.map(\.path), ["/p/a"])
    }

    func testAProjectCountsEverySessionAndTerminalItHolds() {
        let shell = ShellRow(id: "s1", cwd: "/p/a", title: "s1", state: .running)
        let projects = build([input("1", cwd: "/p/a"), input("2", cwd: "/p/a"), input("3", cwd: "/p/b")], shells: [shell])
        XCTAssertEqual(projects.map(\.rowCount), [3, 1])
    }

    func testTerminalsListUnderTheirProjectAndAFiledOnlyProjectShows() {
        let s1 = ShellRow(id: "s1", cwd: "/p/linkc", title: "s1", state: .running)
        let s2 = ShellRow(id: "s2", cwd: "/Users/j/school", title: "s2", state: .running)
        let s3 = ShellRow(id: "s3", cwd: "/tmp", title: "s3", state: .running)

        let out = SidebarModel.projects(
            inputs: [input("session1", cwd: "/p/linkc")],
            shells: [s1, s2, s3],
            filed: ["s2": "/p/june"],
            order: ["/p/linkc", "/p/june"],
            expandOverrides: [:],
            selectedId: nil
        )
        let projects = out.projects

        XCTAssertEqual(projects.count, 2)
        XCTAssertEqual(projects[0].path, "/p/linkc")
        XCTAssertEqual(projects[0].sessions.map(\.id), ["session1"])
        XCTAssertEqual(projects[0].terminals.map(\.id), ["s1"])

        XCTAssertEqual(projects[1].path, "/p/june")
        XCTAssertEqual(projects[1].name, "june") // last component
        XCTAssertEqual(projects[1].dot, .none) // quiet dot
        XCTAssertEqual(projects[1].sessions.count, 0)
        XCTAssertEqual(projects[1].terminals.map(\.id), ["s2"])

        XCTAssertEqual(out.unfiled.map(\.id), ["s3"])
    }

    func testAFilingForATerminalThatIsNotLiveMakesNoProject() {
        // s2 was filed under /p/june, then stopped: the filing survives (it's restorable), but
        // it is no longer in `shells`. Without a live terminal, /p/june must not show as a project.
        let s1 = ShellRow(id: "s1", cwd: "/p/linkc", title: "s1", state: .running)

        let out = SidebarModel.projects(
            inputs: [],
            shells: [s1],
            filed: ["s1": "/p/linkc", "s2": "/p/june"],
            order: [],
            expandOverrides: [:],
            selectedId: nil
        )

        XCTAssertEqual(out.projects.map(\.path), ["/p/linkc"])
    }

    func testFiledOnlyProjectsFollowTheirTerminalsLaunchOrderRegardlessOfDictionaryOrder() {
        // Filed-only projects are only ever reached through a `filed[id]` lookup (never by
        // iterating the `filed` dictionary), so its own nondeterministic order can never leak in.
        // The order that's left is `shells`' own — the terminals' launch order.
        let shells = ["e", "a", "c", "d", "b"].map { ShellRow(id: "t\($0)", cwd: "/tmp", title: "t\($0)", state: .running) }
        let filed = Dictionary(uniqueKeysWithValues: shells.map { ($0.id, "/p/\($0.title.dropFirst())") })

        let projects = build([], shells: shells, filed: filed, order: [])

        XCTAssertEqual(projects.map(\.path), ["/p/e", "/p/a", "/p/c", "/p/d", "/p/b"])
    }

    func testATerminalInAFolderThatOnlyALaterFiledTerminalMakesAProjectListsUnderIt() {
        // s1 opened first in /p/game, and nothing filed it. s2, opened later, was filed under /p/game.
        // With no session there, /p/game is a project only through s2's filing; s1 still belongs under it.
        let s1 = ShellRow(id: "s1", cwd: "/p/game", title: "s1", state: .running)
        let s2 = ShellRow(id: "s2", cwd: "/p/game", title: "s2", state: .running)

        let out = SidebarModel.projects(
            inputs: [], shells: [s1, s2], filed: ["s2": "/p/game"], order: [], expandOverrides: [:], selectedId: nil)

        XCTAssertEqual(out.projects.map(\.path), ["/p/game"])
        XCTAssertEqual(out.projects.first?.terminals.map(\.id), ["s1", "s2"])
        XCTAssertTrue(out.unfiled.isEmpty)
    }

    @MainActor
    func testATerminalThatChangesFolderFollowsTheFolderRuleUnlessFiled() {
        let store = ShellTerminalStore()
        store.add(id: "s1", cwd: "/Users/j", title: "~")
        store.add(id: "s2", cwd: "/Users/j", title: "~")
        store.updateDirectory(id: "s1", to: "/p/linkc", home: "/Users/j")
        store.updateDirectory(id: "s2", to: "/p/linkc", home: "/Users/j")

        let out = SidebarModel.projects(
            inputs: [input("session1", cwd: "/p/linkc"), input("session2", cwd: "/p/june")],
            shells: store.rows,
            filed: ["s2": "/p/june"],
            order: ["/p/linkc", "/p/june"],
            expandOverrides: [:],
            selectedId: nil
        )

        XCTAssertEqual(out.projects.map(\.path), ["/p/linkc", "/p/june"])
        XCTAssertEqual(out.projects[0].terminals.map(\.id), ["s1"])
        XCTAssertEqual(out.projects[0].terminals.map(\.title), ["linkc"])
        XCTAssertEqual(out.projects[1].terminals.map(\.id), ["s2"], "a filed terminal stays where it was filed")
        XCTAssertTrue(out.unfiled.isEmpty)
    }

    func testATerminalInASubfolderIsNotListedUnderItsParentProject() {
        let s1 = ShellRow(id: "s1", cwd: "/p/linkc/Sources", title: "s1", state: .running)

        let out = SidebarModel.projects(
            inputs: [input("session1", cwd: "/p/linkc")],
            shells: [s1],
            filed: [:],
            order: [],
            expandOverrides: [:],
            selectedId: nil
        )

        XCTAssertEqual(out.projects.map(\.path), ["/p/linkc"])
        XCTAssertTrue(out.projects[0].terminals.isEmpty)
        XCTAssertEqual(out.unfiled.map(\.id), ["s1"])
    }

    func testASessionRowCarriesItsState() throws {
        let session = Session(id: "s1", cwd: "/repo", title: "Claude", state: .working, agentKind: .claude)
        let input = SidebarModel.Input(session: session, title: "Claude", status: SessionRowStatus(text: "1m", tone: .working))
        let row = try XCTUnwrap(SidebarModel.projects(inputs: [input], order: [], expandOverrides: [:], selectedId: nil)
            .projects.first?.sessions.first)
        XCTAssertEqual(row.state, .working)
    }

    // MARK: - A session whose subagents still run

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// The project of one session in `state`, built the way the app builds it: the session's status from the
    /// attention rule, given how many subagents run.
    private func project(_ state: SessionState, subagents: Int, lastSeen: Date? = nil) -> SidebarProject {
        let session = Session(id: "s1", cwd: "/repo", title: "Claude", state: state, stateChangedAt: t0)
        let status = SessionAttention.status(
            state: state, stateChangedAt: t0, turnStartedAt: t0, lastSeen: lastSeen, onScreen: false, rateLimited: false,
            subagents: subagents, now: t0.addingTimeInterval(26 * 3600))
        let input = SidebarModel.Input(session: session, title: "Claude", status: status)
        return SidebarModel.projects(inputs: [input], order: [], expandOverrides: [:], selectedId: nil).projects[0]
    }

    private func row(_ state: SessionState, subagents: Int, lastSeen: Date? = nil) -> SidebarSessionRow {
        project(state, subagents: subagents, lastSeen: lastSeen).sessions[0]
    }

    private func dot(_ state: SessionState, subagents: Int, lastSeen: Date? = nil) -> ProjectDot {
        project(state, subagents: subagents, lastSeen: lastSeen).dot
    }

    /// The tree row of a session that finished but runs subagents draws the working glyph and says how many,
    /// where it would otherwise read the idle age ("○ Claude 26h").
    func testARowWithRunningSubagentsDrawsTheWorkingGlyphAndSaysHowMany() {
        let idle = row(.finished, subagents: 0, lastSeen: t0)
        XCTAssertEqual(TUIGlyph.session(state: idle.state, tone: idle.status.tone, limited: false), .idle)
        XCTAssertEqual(idle.status.text, "26h")

        let working = row(.finished, subagents: 2, lastSeen: t0)
        XCTAssertEqual(TUIGlyph.session(state: working.state, tone: working.status.tone, limited: false), .working)
        XCTAssertEqual(working.status.text, "2 subagents")
    }

    /// The project's dot follows the row, in both directions: the subagents finishing puts it back.
    func testAProjectsDotIsWorkingWhileItsSessionsSubagentsRunAndIdleAfter() {
        XCTAssertEqual(dot(.finished, subagents: 2, lastSeen: t0), .working)
        XCTAssertEqual(dot(.ready, subagents: 1), .working)
        XCTAssertEqual(dot(.finished, subagents: 0, lastSeen: t0), .none)
        XCTAssertEqual(dot(.ready, subagents: 0), .none)
    }

    /// A permission wait or an error still colors the dot coral, and so does a finished turn nobody has seen
    /// once its subagents are gone; while they run the session is at work.
    func testWhatNeedsYouKeepsTheProjectsDotCoral() {
        XCTAssertEqual(dot(.waitingPermission, subagents: 2), .attention)
        XCTAssertEqual(dot(.error, subagents: 2), .attention)
        XCTAssertEqual(dot(.finished, subagents: 2), .working)
        XCTAssertEqual(dot(.finished, subagents: 0), .attention)
    }

    // MARK: - adopted terminals

    private func adoptedInput(_ id: String, cwd: String, agent: AgentKind = .codex) -> SidebarModel.Input {
        SidebarModel.Input(
            session: Session(id: id, cwd: cwd, title: "adopted-\(id)", agentKind: agent, adoptedTerminal: true),
            title: "title-\(id)",
            status: SessionRowStatus(text: "text-\(id)", tone: .quiet))
    }

    func testAnAdoptedTerminalIsOneRowNotTwo() {
        let row = ShellRow(id: "t1", cwd: "/p/linkc", title: "t1", state: .running, detectedAgent: .codex)
        let adopted = adoptedInput("t1", cwd: "/p/linkc")
        let out = SidebarModel.projects(
            inputs: [adopted], shells: TerminalAdoption.visible(shells: [row], sessions: [adopted.session]),
            order: [], expandOverrides: [:], selectedId: nil)
        XCTAssertEqual(out.projects.map(\.sessions.count), [1])
        XCTAssertEqual(out.projects[0].terminals.map(\.id), [])
        XCTAssertEqual(out.projects[0].rowCount, 1)
        XCTAssertTrue(out.unfiled.isEmpty)
        XCTAssertTrue(out.projects[0].sessions[0].adopted)
    }

    func testALaunchedSessionsRowIsNotAdopted() {
        XCTAssertFalse(build([input("1", cwd: "/p/a")])[0].sessions[0].adopted)
    }

    func testAnAdoptedSessionIsListedUnderTheProjectItsTerminalWasFiledUnder() {
        let out = SidebarModel.projects(
            inputs: [input("s1", cwd: "/p/june"), adoptedInput("t1", cwd: "/p/linkc")],
            filed: ["t1": "/p/june"], order: [], expandOverrides: [:], selectedId: "t1")
        XCTAssertEqual(out.projects.map(\.path), ["/p/june"], "its folder's project has nothing else, so it makes no row")
        XCTAssertEqual(out.projects[0].sessions.map(\.id), ["s1", "t1"])
        XCTAssertTrue(out.projects[0].isExpanded, "the project holding the selected row is open")
    }

    /// A row filed away from its folder can be moved back out; one at home has nothing to move out of.
    func testAnAdoptedSessionFiledAwayFromItsFolderNamesTheProjectItCanLeave() {
        let out = SidebarModel.projects(
            inputs: [input("s1", cwd: "/p/june"), adoptedInput("t1", cwd: "/p/linkc"), adoptedInput("t2", cwd: "/p/june")],
            filed: ["t1": "/p/june", "t2": "/p/june"], order: [], expandOverrides: [:], selectedId: nil)
        let rows = Dictionary(uniqueKeysWithValues: out.projects[0].sessions.map { ($0.id, $0) })
        XCTAssertEqual(rows["t1"]?.filedUnder, "/p/june")
        XCTAssertNil(rows["t2"]?.filedUnder, "filed under its own folder: the folder rule would file it back")
        XCTAssertNil(rows["s1"]?.filedUnder)
    }

    /// "Stop all sessions" has nothing to stop in a project whose sessions are all terminals of the user's.
    func testAProjectWithOnlyAdoptedSessionsHasNoLaunchedOnes() {
        let only = SidebarModel.projects(
            inputs: [adoptedInput("t1", cwd: "/p/linkc")], filed: [:], order: [], expandOverrides: [:], selectedId: nil)
        XCTAssertTrue(only.projects[0].launchedSessions.isEmpty)
        let mixed = SidebarModel.projects(
            inputs: [input("s1", cwd: "/p/linkc"), adoptedInput("t1", cwd: "/p/linkc")],
            filed: [:], order: [], expandOverrides: [:], selectedId: nil)
        XCTAssertFalse(mixed.projects[0].launchedSessions.isEmpty)
    }

    func testAnAdoptedSessionWithNoFilingIsListedUnderItsFolder() {
        let out = SidebarModel.projects(
            inputs: [adoptedInput("t1", cwd: "/p/linkc")], filed: ["other": "/p/june"],
            order: [], expandOverrides: [:], selectedId: nil)
        XCTAssertEqual(out.projects.map(\.path), ["/p/linkc"])
    }

    func testAFiledAdoptedSessionLeavesItsFoldersProjectToItsOtherSessions() {
        let out = SidebarModel.projects(
            inputs: [input("s1", cwd: "/p/linkc"), adoptedInput("t1", cwd: "/p/linkc")],
            filed: ["t1": "/p/june"], order: [], expandOverrides: [:], selectedId: nil)
        XCTAssertEqual(out.projects.map(\.path), ["/p/linkc", "/p/june"])
        XCTAssertEqual(out.projects[0].sessions.map(\.id), ["s1"])
        XCTAssertEqual(out.projects[1].sessions.map(\.id), ["t1"])
        XCTAssertEqual(out.projects[1].name, "june")
    }
}
