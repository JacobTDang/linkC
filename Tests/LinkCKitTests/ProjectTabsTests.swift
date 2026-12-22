import XCTest
@testable import LinkCKit

final class ProjectTabsTests: XCTestCase {
    private func session(_ id: String, _ cwd: String, _ state: SessionState = .ready, agent: AgentKind = .claude) -> Session {
        var session = Session(id: id, cwd: cwd, title: "title-\(id)", state: state)
        session.agentKind = agent
        return session
    }

    private func shell(_ id: String, _ cwd: String) -> ShellRow {
        ShellRow(id: id, cwd: cwd, title: "shell-\(id)", state: .running)
    }

    func testTheBoardAppearsOnlyWhenItWasAdded() {
        let session = session("a", "/p")
        let withoutBoard = ProjectTabs.tabs(
            project: "/p", sessions: [session], shells: [], titles: [:], boardAdded: false)
        let withBoard = ProjectTabs.tabs(
            project: "/p", sessions: [session], shells: [], titles: [:], boardAdded: true)

        XCTAssertEqual(withoutBoard.map(\.id), ["a"])
        XCTAssertEqual(withBoard.map(\.id), [ProjectTabs.boardID("/p"), "a"])
    }

    func testDigitsAndCyclingUseStripOrderWithoutABoard() {
        let tabs = ProjectTabs.tabs(
            project: "/p", sessions: [session("a", "/p"), session("b", "/p")], shells: [], titles: [:],
            boardAdded: false)

        XCTAssertEqual(ProjectTabs.tab(forDigit: 1, in: tabs)?.id, "a")
        XCTAssertEqual(ProjectTabs.tab(forDigit: 2, in: tabs)?.id, "b")
        XCTAssertNil(ProjectTabs.tab(forDigit: 1, in: []))
        XCTAssertEqual(ProjectTabs.cycle(from: "b", in: tabs, backwards: false)?.id, "a")
        XCTAssertEqual(ProjectTabs.cycle(from: "a", in: tabs, backwards: true)?.id, "b")
        XCTAssertEqual(ProjectTabs.cycle(from: "gone", in: tabs, backwards: false)?.id, "b",
                       "an unknown current counts as the first tab")
    }

    func testFallbackPrefersThePreviouslySelectedTabWhenItRemains() {
        let tabs = [
            ProjectTab(id: "a", kind: .agent(.claude), title: "a", isWorking: false),
            ProjectTab(id: "b", kind: .terminal, title: "b", isWorking: false),
        ]

        XCTAssertEqual(ProjectTabs.fallback(in: tabs, preferring: "b")?.id, "b")
        XCTAssertEqual(ProjectTabs.fallback(in: tabs, preferring: "gone")?.id, "a")
        XCTAssertEqual(ProjectTabs.fallback(in: [], preferring: "b"), nil)
    }

    private func agentTab(_ id: String) -> ProjectTab {
        ProjectTab(id: id, kind: .agent(.claude), title: id, isWorking: false)
    }

    func testClosingTheSelectedTabPicksTheProjectsFirstRemainingTab() {
        let tabs = [agentTab("a"), agentTab("b"), agentTab("c")]

        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: "a")?.id, "b",
                       "the rule's first remaining tab, not the last one the terminal manager would fall to")
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "b", in: tabs, selected: "b")?.id, "a")
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "c", in: tabs, selected: "c")?.id, "a")
    }

    func testTheReplacementIsAlwaysATabOfTheProjectNeverOneFromElsewhere() {
        let tabs = ProjectTabs.tabs(
            project: "/p", sessions: [session("a", "/p"), session("b", "/p"), session("z", "/other")], shells: [],
            titles: [:], boardAdded: false)

        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "b", in: tabs, selected: "b")?.id, "a")
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: "a")?.id, "b",
                       "z is the manager's last session, but it is not one of this project's tabs")
    }

    func testClosingATabThatIsNotSelectedKeepsTheSelection() {
        let tabs = [agentTab("a"), agentTab("b"), agentTab("c")]

        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: "c")?.id, "c")
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "c", in: tabs, selected: "b")?.id, "b")
    }

    func testASelectionOutsideTheProjectFallsToTheFirstRemainingTab() {
        let tabs = [agentTab("a"), agentTab("b")]

        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: "elsewhere")?.id, "b")
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: nil)?.id, "b")
    }

    func testClosingTheOnlyTabHasNoReplacement() {
        XCTAssertNil(ProjectTabs.replacement(afterClosing: "a", in: [agentTab("a")], selected: "a"))
        XCTAssertNil(ProjectTabs.replacement(afterClosing: "a", in: [], selected: nil))
    }

    func testTheClosingTabIsNeverTheReplacement() {
        let tabs = [agentTab("a"), agentTab("b")]

        for closing in ["a", "b"] {
            for selected in [nil, "a", "b", "gone"] {
                XCTAssertNotEqual(ProjectTabs.replacement(afterClosing: closing, in: tabs, selected: selected)?.id, closing)
            }
        }
    }

    func testTheBoardIsTheReplacementWhenItIsTheFirstTabLeft() {
        let tabs = ProjectTabs.tabs(
            project: "/p", sessions: [session("a", "/p"), session("b", "/p")], shells: [shell("s", "/p")], titles: [:],
            boardAdded: true)

        XCTAssertEqual(ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: "a")?.kind, .board)
        XCTAssertEqual(ProjectTabs.replacement(afterClosing: ProjectTabs.boardID("/p"), in: tabs,
                                               selected: ProjectTabs.boardID("/p"))?.id, "a")
    }

    /// The order close() follows: the replacement is selected while the closing session still exists, so removing it
    /// leaves the selection alone and the manager's own fall-through to its last session never runs.
    @MainActor
    func testSelectingTheReplacementFirstLeavesNothingElseSelectedWhenTheSessionIsRemoved() {
        let manager = TerminalSessionManager()
        for (id, cwd) in [("a", "/p"), ("b", "/p"), ("c", "/p"), ("z", "/other")] {
            manager.makeSession(id: id, cwd: cwd, title: id, agentKind: .claude)
        }
        manager.select("a")
        var selectionsLeft: [String?] = []
        manager.onSelectionWillChange = { selectionsLeft.append(manager.selectedId) }
        let tabs = ProjectTabs.tabs(
            project: "/p", sessions: [session("a", "/p"), session("b", "/p"), session("c", "/p"), session("z", "/other")],
            shells: [], titles: [:], boardAdded: false)

        let replacement = ProjectTabs.replacement(afterClosing: "a", in: tabs, selected: manager.selectedId)
        if let replacement { manager.select(replacement.id) }
        manager.remove("a")

        XCTAssertEqual(manager.selectedId, "b")
        XCTAssertEqual(selectionsLeft, ["a"], "only the closing session was ever left: the other project's z was never selected")
    }

    func testTheBoardComesFirstThenAgentsThenTerminals() {
        let tabs = ProjectTabs.tabs(
            project: "/p/june",
            sessions: [session("a1", "/p/june"), session("x", "/p/other"), session("a2", "/p/june/", agent: .codex)],
            shells: [shell("s1", "/p/june"), shell("s2", "/p/other")],
            titles: ["a1": "audio pipeline"], boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID("/p/june"), "a1", "a2", "s1"])
        XCTAssertEqual(tabs[0].kind, .board)
        XCTAssertEqual(tabs[1].title, "audio pipeline", "a live title wins")
        XCTAssertEqual(tabs[2].kind, .agent(.codex))
        XCTAssertEqual(tabs[3].kind, .terminal)
    }

    func testAProjectWithNoSessionsHasOnlyItsBoard() {
        XCTAssertEqual(ProjectTabs.tabs(project: "/p/empty", sessions: [], shells: [], titles: [:], boardAdded: true).map(\.kind), [.board])
    }

    func testAWorkingSessionIsMarked() {
        let tabs = ProjectTabs.tabs(project: "/p", sessions: [session("a", "/p", .working), session("b", "/p", .finished)], shells: [], titles: [:], boardAdded: true)
        XCTAssertEqual(tabs.map(\.isWorking), [false, true, false])
    }

    /// A session whose own turn ended while its subagents still run is mid-work: closing it asks first.
    func testASessionWithRunningSubagentsIsMarkedWorkingAndStopsBeingOnceTheyEnd() {
        let sessions = [
            session("a", "/p", .finished), session("b", "/p", .finished), session("c", "/p", .waitingPermission),
            session("d", "/p", .error), session("e", "/p", .working),
        ]
        func marks(running: Int) -> [Bool] {
            ProjectTabs.tabs(project: "/p", sessions: sessions, shells: [], titles: [:], boardAdded: true,
                             subagents: { $0.id == "b" ? 0 : running }).map(\.isWorking)
        }
        // The Board, then a finished with subagents, b finished without, a permission wait, an error, a working turn.
        XCTAssertEqual(marks(running: 2), [false, true, false, false, false, true])
        XCTAssertEqual(marks(running: 0), [false, false, false, false, false, true])
    }

    func testDigitsPickTabsInOrder() {
        let tabs = ProjectTabs.tabs(project: "/p", sessions: [session("a", "/p")], shells: [], titles: [:], boardAdded: true)
        XCTAssertEqual(ProjectTabs.tab(forDigit: 1, in: tabs)?.kind, .board)
        XCTAssertEqual(ProjectTabs.tab(forDigit: 2, in: tabs)?.id, "a")
        XCTAssertNil(ProjectTabs.tab(forDigit: 3, in: tabs))
        XCTAssertNil(ProjectTabs.tab(forDigit: 0, in: tabs))
    }

    func testCyclingWrapsBothWays() {
        let tabs = ProjectTabs.tabs(project: "/p", sessions: [session("a", "/p"), session("b", "/p")], shells: [], titles: [:], boardAdded: true)
        XCTAssertEqual(ProjectTabs.cycle(from: "b", in: tabs, backwards: false)?.kind, .board)
        XCTAssertEqual(ProjectTabs.cycle(from: ProjectTabs.boardID("/p"), in: tabs, backwards: true)?.id, "b")
        XCTAssertEqual(ProjectTabs.cycle(from: "gone", in: tabs, backwards: false)?.id, "a", "an unknown current starts from the Board")
    }

    func testAFiledTerminalIsATabOfItsProject() {
        let tabs = ProjectTabs.tabs(
            project: "/p/june",
            sessions: [],
            shells: [shell("s1", "/Users/j/school")],
            filed: ["s1": "/p/june"],
            titles: [:], boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID("/p/june"), "s1"])
    }

    func testATerminalFiledElsewhereIsLeftOutOfItsFoldersProjectTabs() {
        // s1's folder is /p/linkc, but it's filed under /p/june: it belongs to june, so linkc's
        // strip must not show it.
        let tabs = ProjectTabs.tabs(
            project: "/p/linkc",
            sessions: [],
            shells: [shell("s1", "/p/linkc")],
            filed: ["s1": "/p/june"],
            titles: [:], boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID("/p/linkc")])
    }

    func testAnAdoptedSessionKeepsTheProjectItsTerminalWasFiledUnder() {
        let adopted = Session(id: "t1", cwd: "/p/linkc", title: "t", agentKind: .codex, adoptedTerminal: true)
        let filed = ["t1": "/p/june"]
        XCTAssertEqual(
            ProjectTabs.tabs(project: "/p/june", sessions: [adopted], shells: [], filed: filed, titles: [:], boardAdded: true).map(\.id),
            [ProjectTabs.boardID("/p/june"), "t1"])
        XCTAssertEqual(
            ProjectTabs.tabs(project: "/p/linkc", sessions: [adopted], shells: [], filed: filed, titles: [:], boardAdded: true).map(\.id),
            [ProjectTabs.boardID("/p/linkc")], "filed elsewhere, it is not a tab of its folder's project")
    }

    /// Closing the tab of an adopted terminal closes the terminal, whose shell the user owns: its button says so.
    func testTheCloseButtonOfAnAdoptedTabSaysItClosesTheTerminal() {
        let adopted = Session(id: "t1", cwd: "/p/linkc", title: "t", agentKind: .codex, adoptedTerminal: true)
        let launched = Session(id: "l1", cwd: "/p/linkc", title: "l", agentKind: .codex)
        let tabs = ProjectTabs.tabs(project: "/p/linkc", sessions: [adopted, launched], shells: [], titles: [:], boardAdded: true)
        XCTAssertEqual(tabs.first { $0.id == "t1" }?.closeHelp, "Close this terminal")
        XCTAssertEqual(tabs.first { $0.id == "l1" }?.closeHelp, "Stop this session")
        XCTAssertEqual(ProjectTab(id: "s", kind: .split, title: "Split", isWorking: false).closeHelp, "Close the split")
    }

    func testAnAdoptedTerminalIsOneTabAcrossItsAdoption() {
        // The same id is a terminal tab before the agent starts and the session's tab while it runs.
        let row = shell("t1", "/p/linkc")
        let before = ProjectTabs.tabs(project: "/p/linkc", sessions: [], shells: [row], titles: [:], boardAdded: true)
        XCTAssertEqual(before.map(\.id), [ProjectTabs.boardID("/p/linkc"), "t1"])
        XCTAssertEqual(before.last?.kind, .terminal)

        let adopted = Session(id: "t1", cwd: "/p/linkc", title: "t", agentKind: .codex, adoptedTerminal: true)
        let during = ProjectTabs.tabs(
            project: "/p/linkc", sessions: [adopted], shells: TerminalAdoption.visible(shells: [row], sessions: [adopted]), titles: [:], boardAdded: true)
        XCTAssertEqual(during.map(\.id), [ProjectTabs.boardID("/p/linkc"), "t1"])
        XCTAssertEqual(during.last?.kind, .agent(.codex))
    }

    func testAppTabsComeLastInOpenOrder() {
        let tabs = ProjectTabs.tabs(
            project: "/p/circuit",
            sessions: [session("a1", "/p/circuit")],
            shells: [shell("s1", "/p/circuit")],
            titles: [:],
            openApps: [OpenApp(folder: "/p/circuit", name: "Circuit MCP"), OpenApp(folder: "/tools/notes/", name: "Notes")],
            boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [
            ProjectTabs.boardID("/p/circuit"), "a1", "s1",
            "app:/p/circuit#/p/circuit", "app:/p/circuit#/tools/notes",
        ])
        XCTAssertEqual(tabs[3].kind, .app)
        XCTAssertEqual(tabs[3].title, "Circuit MCP")
        XCTAssertFalse(tabs[3].isWorking, "closing an app tab needs no confirmation")
    }

    func testModTabsComeAfterTheApps() {
        let tabs = ProjectTabs.tabs(
            project: "/p/circuit", sessions: [session("a1", "/p/circuit")], shells: [], titles: [:],
            openApps: [OpenApp(folder: "/p/circuit", name: "Circuit MCP")],
            modTabs: [(id: ProjectTabs.modTabID(surfaceID: "user/progress#tab#overview"), title: "Progress")],
            boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [
            ProjectTabs.boardID("/p/circuit"), "a1", "app:/p/circuit#/p/circuit", "mod:user/progress#tab#overview",
        ])
        XCTAssertEqual(tabs.last?.kind, .mod)
        XCTAssertEqual(tabs.last?.title, "Progress")
        XCTAssertFalse(tabs.last?.isWorking ?? true)
        XCTAssertEqual(ProjectTabs.terminalIDs(tabs), ["a1"], "a mod tab is not a terminal a split may hold")
        XCTAssertEqual(ProjectTabs.tab(forDigit: 4, in: tabs)?.title, "Progress", "⌘4 picks it like any other tab")
    }

    /// The repository's Browser shows as one tab after the mod tabs, can join the split, and is not a terminal.
    func testTheBrowserTabComesLastAndIsSplittableButNotATerminal() {
        let tabs = ProjectTabs.tabs(
            project: "/p", sessions: [session("a", "/p")], shells: [], titles: [:],
            modTabs: [(id: "mod:m.t", title: "Mod")], browser: true, boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID("/p"), "a", "mod:m.t", ProjectTabs.browserID(canonical: "/p")])
        XCTAssertEqual(tabs.last?.kind, .browser)
        XCTAssertEqual(tabs.last?.title, "Browser")
        XCTAssertEqual(tabs.last?.closeHelp, "Close the browser")
        XCTAssertEqual(ProjectTabs.splittableIDs(tabs), ["a", "mod:m.t", "browser:/p"])
        XCTAssertEqual(ProjectTabs.terminalIDs(tabs), ["a"])
        XCTAssertTrue(ProjectTabs.isBrowserTab("browser:/p"))
        XCTAssertFalse(ProjectTabs.isBrowserTab("a"))
        XCTAssertFalse(ProjectTabs.tabs(project: "/p", sessions: [], shells: [], titles: [:], boardAdded: true).contains { $0.kind == .browser })
    }

    /// Every kind of tab, for checks that must hold for each one.
    private let everyKind: [ProjectTab] = [
        ProjectTab(id: "board:/p", kind: .board, title: "Board", isWorking: false),
        ProjectTab(id: "split:/p", kind: .split, title: "Split", isWorking: false),
        ProjectTab(id: "a", kind: .agent(.claude), title: "a", isWorking: false),
        ProjectTab(id: "t", kind: .terminal, title: "t", isWorking: false),
        ProjectTab(id: "app:/p#/p/a", kind: .app, title: "App", isWorking: false),
        ProjectTab(id: "mod:m.t", kind: .mod, title: "Mod", isWorking: false),
        ProjectTab(id: "browser:/p", kind: .browser, title: "Browser", isWorking: false),
    ]

    /// A chip that opens in its own window is dragged out through an AppKit source, which needs something
    /// to carry: a kind with a window and nothing to drag trapped linkC as soon as its chip drew.
    func testEveryChipThatOpensInAWindowHasSomethingToDrag() {
        for tab in everyKind where ProjectTabs.windowItem(for: tab, in: "/p") != nil {
            XCTAssertNotNil(tab.drag, "\(tab.kind) opens in a window, so its chip must carry a drag")
        }
    }

    /// The Browser chip tears off into the Browser's window and drops on a terminal's edge to split, like a terminal.
    func testTheBrowserChipDragsLikeATerminalAndOpensTheBrowsersWindow() {
        let browser = ProjectTab(id: "browser:/p", kind: .browser, title: "Browser", isWorking: false)
        XCTAssertEqual(browser.drag, .terminal("browser:/p"))
        XCTAssertEqual(ProjectTabs.windowItem(for: browser, in: "/p"), .browser("/p"))
    }

    func testEachKindCarriesItsOwnDragAndWindow() {
        let drags = everyKind.map(\.drag)
        XCTAssertEqual(drags, [nil, .split("split:/p"), .terminal("a"), .terminal("t"), .terminal("app:/p#/p/a"), .terminal("mod:m.t"), .terminal("browser:/p")])
        let windows = everyKind.map { ProjectTabs.windowItem(for: $0, in: "/p") }
        XCTAssertEqual(windows, [nil, .split("/p"), .terminal("a"), .terminal("t"), nil, nil, .browser("/p")])
    }

    func testAModTabIDRoundTrips() {
        let id = ProjectTabs.modTabID(surfaceID: "repo:/p/a/progress#tab#overview")
        XCTAssertEqual(ProjectTabs.modSurfaceID(fromTab: id), "repo:/p/a/progress#tab#overview")
        XCTAssertNil(ProjectTabs.modSurfaceID(fromTab: "app:/p/a#/p/a"))
    }

    func testAnAppTabIDNamesItsProjectAndFolder() {
        XCTAssertEqual(ProjectTabs.appTabID(project: "/p/x/", folder: "/tools/notes/."), "app:/p/x#/tools/notes")
    }

    func testSessionCreationCanonicalizesCwd() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-tab-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("RealProject")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let symlink = tempDir.appendingPathComponent("symlink_project")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        let session = Session(id: "s1", cwd: symlink.path, title: "symlink session")
        let canonicalReal = ProjectPath.canonical(realFolder.path)
        XCTAssertEqual(session.cwd, canonicalReal)
        XCTAssertNotEqual(session.cwd, symlink.path)

        let tabs = ProjectTabs.tabs(project: canonicalReal, sessions: [session], shells: [], titles: [:], boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID(canonicalReal), "s1"])
    }

    func testTheBoardTabIsTheBoardIDOfTheProjectHoweverItsPathIsWritten() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-tab-board-\(UUID().uuidString)")
        let realFolder = tempDir.appendingPathComponent("RealProject")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let symlink = tempDir.appendingPathComponent("symlink_project")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        for path in [symlink.path, realFolder.path, realFolder.path + "/"] {
            let tabs = ProjectTabs.tabs(project: path, sessions: [], shells: [], titles: [:], boardAdded: true)
            XCTAssertEqual(tabs.first?.id, ProjectTabs.boardID(path), "written as \(path)")
        }
    }

    func testAnActiveSplitIsTheTabAfterTheBoard() {
        let project = ProjectPath.canonical(NSTemporaryDirectory())
        let a = Session(id: "A", cwd: project, title: "a")
        let b = Session(id: "B", cwd: project, title: "b")
        let tabs = ProjectTabs.tabs(project: project, sessions: [a, b], shells: [], titles: [:],
                                    split: ProjectSplit(members: ["A", "B"], focused: "A"), boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID(canonical: project), ProjectTabs.splitID(canonical: project), "A", "B"])
        XCTAssertEqual(tabs[1].kind, .split)
        XCTAssertEqual(tabs[1].title, "Split")
        XCTAssertFalse(tabs[1].isWorking, "closing a split stops nothing, so it never asks first")
    }

    func testAnActiveSplitComesFirstWithoutTheBoard() {
        let project = ProjectPath.canonical(NSTemporaryDirectory())
        let a = Session(id: "A", cwd: project, title: "a")
        let b = Session(id: "B", cwd: project, title: "b")
        let tabs = ProjectTabs.tabs(project: project, sessions: [a, b], shells: [], titles: [:],
                                    split: ProjectSplit(members: ["A", "B"], focused: "A"), boardAdded: false)

        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.splitID(canonical: project), "A", "B"])
        XCTAssertEqual(tabs.first?.kind, .split)
    }

    func testASplitWithFewerThanTwoLiveMembersHasNoTab() {
        let project = ProjectPath.canonical(NSTemporaryDirectory())
        let a = Session(id: "A", cwd: project, title: "a")
        let tabs = ProjectTabs.tabs(project: project, sessions: [a], shells: [], titles: [:],
                                    split: ProjectSplit(members: ["A", "GONE"]), boardAdded: true)
        XCTAssertFalse(tabs.contains { $0.kind == .split })
    }

    /// The terminals a split may hold: the agent and terminal tabs, in strip order, never the Board, Split or an app.
    func testTerminalIDsAreTheAgentAndTerminalTabsInOrder() {
        let tabs = [
            ProjectTab(id: "board:/p", kind: .board, title: "Board", isWorking: false),
            ProjectTab(id: "split:/p", kind: .split, title: "Split", isWorking: false),
            ProjectTab(id: "A", kind: .agent(.claude), title: "a", isWorking: false),
            ProjectTab(id: "T", kind: .terminal, title: "t", isWorking: false),
            ProjectTab(id: "B", kind: .agent(.codex), title: "b", isWorking: true),
            ProjectTab(id: "app:/p#/f", kind: .app, title: "App", isWorking: false),
        ]
        XCTAssertEqual(ProjectTabs.terminalIDs(tabs), ["A", "T", "B"])
        XCTAssertEqual(ProjectTabs.terminalIDs([]), [])
    }

    func testProjectTabsSpeedWithTwentySessions() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-tab-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let canonical = ProjectPath.canonical(tempDir.path)
        let sessions = (1...20).map { i in
            Session(id: "s\(i)", cwd: canonical, title: "Session \(i)", state: i == 1 ? .working : .ready)
        }

        let baseline = ThreadCPUTime.elapsed {
            for _ in 0..<500 {
                for _ in 0..<20 {
                    _ = ProjectPath.onDisk(canonical)
                }
            }
        }

        let elapsed = ThreadCPUTime.elapsed {
            for _ in 0..<500 {
                _ = ProjectTabs.tabs(project: canonical, sessions: sessions, shells: [], titles: [:], boardAdded: true)
            }
        }
        XCTAssertLessThan(elapsed, baseline / 2, "500 calls over 20 sessions should avoid per-session disk lookups, took \(elapsed)s vs baseline \(baseline)s")
    }
}
