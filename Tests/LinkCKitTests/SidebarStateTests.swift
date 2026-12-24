import XCTest
@testable import LinkCKit

@MainActor
final class SidebarStateTests: XCTestCase {
    nonisolated(unsafe) private var defaults: UserDefaults!

    override func setUp() {
        defaults = InMemoryUserDefaults()
    }

    func testAFreshStateIsEmptyWithEverySectionClosed() {
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, [])
        XCTAssertEqual(state.expandOverrides, [:])
        for section in SidebarState.Section.allCases {
            XCTAssertFalse(state.isOpen(section), "\(section) should start closed")
        }
    }

    func testProjectsKeepTheOrderTheyWereFirstSeenIn() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/a", "/b"])
        state.noteProjects(["/c", "/b", "/a"])
        XCTAssertEqual(state.projectOrder, ["/a", "/b", "/c"])
    }

    func testEverythingSurvivesARelaunch() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/a", "/b"])
        state.setExpanded("/a", true)
        state.toggle(.earlier)
        let reloaded = SidebarState(defaults: defaults)
        XCTAssertEqual(reloaded.projectOrder, ["/a", "/b"])
        XCTAssertEqual(reloaded.expandOverrides, ["/a": true])
        XCTAssertTrue(reloaded.isOpen(.earlier))
        XCTAssertFalse(reloaded.isOpen(.servers))
    }

    func testToggleOpensAndClosesASection() {
        let state = SidebarState(defaults: defaults)
        state.toggle(.more)
        XCTAssertTrue(state.isOpen(.more))
        state.toggle(.more)
        XCTAssertFalse(state.isOpen(.more))
    }

    func testPruneKeepsOnlyFoldersStillInUse() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/a", "/b", "/c"])
        state.setExpanded("/b", true)
        state.prune(keeping: ["/a", "/c"])
        XCTAssertEqual(state.projectOrder, ["/a", "/c"])
        XCTAssertEqual(state.expandOverrides, [:])
        XCTAssertEqual(SidebarState(defaults: defaults).projectOrder, ["/a", "/c"])
    }

    func testAProjectThatTurnsCoralExpandsAndAManualCollapseSticksWhileItStaysCoral() {
        let state = SidebarState(defaults: defaults)
        state.noteCoral(["/a"])
        XCTAssertEqual(state.expandOverrides["/a"], true)
        state.setExpanded("/a", false)
        state.noteCoral(["/a"])
        XCTAssertEqual(state.expandOverrides["/a"], false, "still coral: the manual collapse sticks")
        state.noteCoral([])
        state.noteCoral(["/a"])
        XCTAssertEqual(state.expandOverrides["/a"], true, "coral again: expands again")
    }

    func testMovingIntoAProjectOpensItAgain() {
        let state = SidebarState(defaults: defaults)
        state.noteSelectedProject("/a")
        state.setExpanded("/a", false)
        state.noteSelectedProject("/a")
        XCTAssertEqual(state.expandOverrides["/a"], false, "still the selected project: the collapse sticks")
        state.noteSelectedProject("/b")
        state.noteSelectedProject("/a")
        XCTAssertEqual(state.expandOverrides["/a"], true, "moved away and back: it opens again")
    }

    /// Closing the agent on screen moves the selection out of its project. The project must stay
    /// open: arriving in it marked it open, rather than leaving it open only while it held the
    /// selection.
    func testAProjectStaysOpenAfterTheSelectionLeavesIt() {
        let state = SidebarState(defaults: defaults)
        state.noteSelectedProject("/a")
        state.noteSelectedProject(nil)
        XCTAssertEqual(state.expandOverrides["/a"], true)
        XCTAssertEqual(SidebarModel.projects(
            inputs: [SidebarModel.Input(
                session: Session(id: "s2", cwd: "/a", title: "a"),
                title: "t", status: SessionRowStatus(text: "", tone: .quiet))],
            order: ["/a"], expandOverrides: state.expandOverrides, selectedId: nil
        ).projects.first?.isExpanded, true)
    }

    func testUnreadableStoredStateStartsFresh() {
        defaults.set(Data("not json".utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, [])
        XCTAssertEqual(state.expandOverrides, [:])
    }

    func testABoardViewportIsRememberedPerProjectAndPruned() {
        let state = SidebarState(defaults: defaults)
        XCTAssertNil(state.boardViewport(for: "/p"))
        let viewport = BoardViewport(originX: 12, originY: -40, zoom: 1.5)
        state.setBoardViewport(viewport, for: "/p")
        XCTAssertEqual(state.boardViewport(for: "/p"), viewport)
        XCTAssertNil(state.boardViewport(for: "/other"))
        XCTAssertEqual(SidebarState(defaults: defaults).boardViewport(for: "/p"), viewport, "it survives a relaunch")
        state.prune(keeping: ["/other"])
        XCTAssertNil(state.boardViewport(for: "/p"))
    }

    func testFilingsPersistAndPrune() {
        let state = SidebarState(defaults: defaults)
        state.file(terminal: "t1", under: "/p/june")

        let reloaded = SidebarState(defaults: defaults)
        XCTAssertEqual(reloaded.terminalProjects, ["t1": "/p/june"])

        reloaded.unfile(terminal: "t1")
        XCTAssertEqual(reloaded.terminalProjects, [:])

        reloaded.file(terminal: "t1", under: "/p/june")
        reloaded.file(terminal: "t2", under: "/p/linkc")

        reloaded.pruneTerminals(keeping: ["t2"])
        XCTAssertEqual(reloaded.terminalProjects, ["t2": "/p/linkc"])
    }

    // MARK: - Role labels

    func testARoleLabelSurvivesARelaunchAndCanBeChangedAndRemoved() {
        let state = SidebarState(defaults: defaults)
        XCTAssertNil(state.label(of: "s1"))
        state.setLabel(.orchestrator, of: "s1")
        state.setLabel(.orchestrator, of: "s2")
        state.setLabel(.manager, of: "s3")
        XCTAssertEqual(state.orchestrators, ["s1", "s2"], "several sessions may carry one label")

        let reloaded = SidebarState(defaults: defaults)
        XCTAssertEqual(reloaded.labels, ["s1": .orchestrator, "s2": .orchestrator, "s3": .manager])
        reloaded.setLabel(nil, of: "s1")
        reloaded.setLabel(.worker, of: "s2")
        XCTAssertEqual(SidebarState(defaults: defaults).labels, ["s2": .worker, "s3": .manager])
    }

    /// linkC had only the orchestrator label before, kept as a list of sessions.
    func testOrchestratorLabelsAnOlderLinkCWroteAreKept() {
        let json = """
        {"projectOrder":[],"expandOverrides":{},"openSections":[],"orchestrators":["s1","s2"]}
        """
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.orchestrators, ["s1", "s2"])
        state.setLabel(nil, of: "s1")
        XCTAssertEqual(SidebarState(defaults: defaults).labels, ["s2": .orchestrator], "and a removed one does not come back")
    }

    func testAcceptingPermissionPromptsIsSetPerProjectAndKept() {
        let state = SidebarState(defaults: defaults)
        XCTAssertFalse(state.acceptsPermissions(in: "/a"), "off until the user turns it on")
        state.setAcceptsPermissions(in: "/a/", true)
        XCTAssertTrue(state.acceptsPermissions(in: "/a"))
        XCTAssertFalse(state.acceptsPermissions(in: "/a/b"), "a folder inside it is another project")
        XCTAssertFalse(state.acceptsPermissions(in: "/b"))

        state.prune(keeping: [])
        let reloaded = SidebarState(defaults: defaults)
        XCTAssertTrue(reloaded.acceptsPermissions(in: "/a"), "a project without a session keeps its setting")
        reloaded.setAcceptsPermissions(in: "/a", false)
        XCTAssertFalse(SidebarState(defaults: defaults).acceptsPermissions(in: "/a"))
    }

    // MARK: - Worktrees

    private let fix = WorktreePlace(repo: "/p/app", top: "/w/fix")

    func testWorktreesAreRememberedAsGitNamedThem() {
        let state = SidebarState(defaults: defaults)
        state.noteWorktrees(["/w/fix": .repo("/p/app", worktree: "/w/fix"), "/p/app": .repo("/p/app"), "/w/odd": .failed("busy")])
        XCTAssertEqual(state.worktrees, ["/w/fix": fix])
        XCTAssertEqual(SidebarState(defaults: defaults).worktrees, ["/w/fix": fix], "and after a relaunch, before git answers")

        state.noteWorktrees(["/w/fix": .failed("busy")])
        XCTAssertEqual(state.worktrees, ["/w/fix": fix], "a failure takes nothing back")
        state.noteWorktrees(["/w/fix": .repo("/w/fix")])
        XCTAssertEqual(state.worktrees, [:])
    }

    /// The repo has no session of its own, but its group is what the worktree's rows show in.
    func testAWorktreeInUseKeepsItsReposPlaceAndCollapse() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/p/app", "/gone", "/w/fix"])
        state.setExpanded("/p/app", false)
        state.noteWorktrees(["/w/fix": .repo("/p/app", worktree: "/w/fix"), "/w/old": .repo("/gone", worktree: "/w/old")])
        state.prune(keeping: ["/w/fix"])
        XCTAssertEqual(state.projectOrder, ["/p/app", "/w/fix"])
        XCTAssertEqual(state.expandOverrides, ["/p/app": false])
        XCTAssertEqual(state.worktrees, ["/w/fix": fix])
    }

    func testARepoFirstOpenedAfterItsWorktreeTakesTheWorktreesPlace() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/w/fix", "/p/zoo"])
        state.noteWorktrees(["/w/fix": .repo("/p/app", worktree: "/w/fix")])
        state.noteProjects(["/p/app"])
        XCTAssertEqual(state.projectOrder, ["/p/app", "/w/fix", "/p/zoo"], "so its group stays where it was")
    }

    func testLabelsOfGoneSessionsArePruned() {
        let state = SidebarState(defaults: defaults)
        state.setLabel(.orchestrator, of: "s1")
        state.setLabel(.manager, of: "s2")
        state.pruneLabels(keeping: ["s2", "s3"])
        XCTAssertEqual(state.labels, ["s2": .manager])
        XCTAssertEqual(SidebarState(defaults: defaults).labels, ["s2": .manager])
    }

    func testAFileWithoutLabelsLoadsWithNone() {
        let json = """
        {"projectOrder":["/a"],"expandOverrides":{},"openSections":[],"terminalProjects":{"t1":"/a"}}
        """
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.labels, [:])
        XCTAssertEqual(state.terminalProjects, ["t1": "/a"], "the rest of the file still loads")
    }

    func testAFilingStandardizesItsPathLikeTheRestOfTheSidebar() {
        let state = SidebarState(defaults: defaults)
        state.file(terminal: "t1", under: "~/june/")
        XCTAssertEqual(state.terminalProjects["t1"], ("~/june" as NSString).standardizingPath)
    }

    func testAStateSavedBeforeFilingsExistedDecodesWithEmptyFilings() {
        let json = """
        {"projectOrder":["/a"],"expandOverrides":{},"openSections":[]}
        """
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, ["/a"])
        XCTAssertEqual(state.terminalProjects, [:])
    }

    func testInUseProjectsAddsTheFiledPathsStandardized() {
        XCTAssertEqual(
            SidebarState.inUseProjects(sessionPaths: ["/p/linkc"], filed: ["t1": "/p/june/./"]),
            ["/p/linkc", "/p/june"])
    }

    func testAFiledOnlyProjectKeepsItsSlotAndCollapseThroughTheStartPrune() {
        let state = SidebarState(defaults: defaults)
        state.noteProjects(["/p/june", "/p/linkc"])
        state.setExpanded("/p/june", false)

        // june has no live session — only a filing — so a naive "sessions + Earlier" keep set
        // would drop it and its collapse; the start prune must not.
        let sessionPaths: Set<String> = ["/p/linkc"]
        let filed = ["t1": "/p/june"]
        state.prune(keeping: SidebarState.inUseProjects(sessionPaths: sessionPaths, filed: filed))

        XCTAssertEqual(state.projectOrder, ["/p/june", "/p/linkc"])
        XCTAssertEqual(state.expandOverrides["/p/june"], false)
    }

    func testOpenAppsAreRememberedPerProjectInOpenOrder() {
        let state = SidebarState(defaults: defaults)
        state.openApp(OpenApp(folder: "/p/circuit", name: "Circuit"), in: "/p/circuit")
        state.openApp(OpenApp(folder: "/tools/notes", name: "Notes"), in: "/p/circuit/")
        state.openApp(OpenApp(folder: "/p/circuit", name: "Circuit"), in: "/p/circuit")
        state.openApp(OpenApp(folder: "/tools/notes", name: "Notes"), in: "/p/june")

        let reloaded = SidebarState(defaults: defaults)
        XCTAssertEqual(reloaded.openApps(in: "/p/circuit").map(\.name), ["Circuit", "Notes"], "one entry per app, in open order")
        XCTAssertEqual(reloaded.openApps(in: "/p/june").map(\.name), ["Notes"])

        reloaded.closeApp(folder: "/p/circuit/", in: "/p/circuit")
        XCTAssertEqual(SidebarState(defaults: defaults).openApps(in: "/p/circuit").map(\.name), ["Notes"])
    }

    func testAStateSavedBeforeAppTabsHasNone() throws {
        defaults.set(Data(#"{"projectOrder": ["/p/a"], "expandOverrides": {}, "openSections": []}"#.utf8), forKey: "sidebarState")
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, ["/p/a"])
        XCTAssertEqual(state.openApps(in: "/p/a"), [])
    }

    func testASplitSurvivesARelaunch() {
        let state = SidebarState(defaults: defaults)
        state.setSplit(ProjectSplit(members: ["A", "B"], focused: "B"), for: "/tmp")
        let reloaded = SidebarState(defaults: defaults)
        XCTAssertEqual(reloaded.split(for: "/tmp"), ProjectSplit(members: ["A", "B"], focused: "B"))
        XCTAssertEqual(reloaded.projectsWithSplits, [ProjectPath.canonical("/tmp")])
    }

    func testASplitsLayoutSurvivesARelaunch() {
        let layout = SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom).inserting("C", onto: "B", edge: .right)
            .resizing(at: [], divider: 0, by: 60, length: 606, gap: 6)
        SidebarState(defaults: defaults).setSplit(ProjectSplit(layout: layout, focused: "B"), for: "/tmp")
        XCTAssertEqual(SidebarState(defaults: defaults).split(for: "/tmp")?.layout, layout)
    }

    func testClearingASplitForgetsIt() {
        let state = SidebarState(defaults: defaults)
        state.setSplit(ProjectSplit(members: ["A", "B"]), for: "/tmp")
        state.clearSplit(for: "/tmp")
        XCTAssertNil(SidebarState(defaults: defaults).split(for: "/tmp"))
    }

    /// A file written before splits existed has no `splits` key at all.
    func testAFileWithoutSplitsLoadsWithNone() throws {
        defaults.set(Data(#"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[]}"#.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, ["/a"])
        XCTAssertTrue(state.projectsWithSplits.isEmpty)
    }

    /// One unreadable split entry is dropped; the rest of the sidebar state, other splits included, loads.
    func testABadSplitEntryIsDroppedAndTheRestLoads() throws {
        let json = #"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[],"splits":{"/a":{"members":["A","B"]},"/b":{"members":42}}}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.projectOrder, ["/a"])
        XCTAssertEqual(state.split(for: "/a")?.members, ["A", "B"])
        XCTAssertNil(state.split(for: "/b"))
    }

    /// The bad entry is rewritten out of the file at load, not left to be logged on every launch.
    func testABadSplitEntryIsRewrittenOutOfTheFile() throws {
        let json = #"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[],"splits":{"/a":{"members":["A","B"]},"/b":{"members":42}}}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        _ = SidebarState(defaults: defaults)
        XCTAssertEqual(try storedSplitProjects(), ["/a"])
        XCTAssertEqual(SidebarState(defaults: defaults).projectsWithSplits, ["/a"])
    }

    /// A `splits` value of the wrong type costs the splits, not the rest of the sidebar state.
    func testASplitsFieldOfTheWrongTypeLoadsTheRestOfTheState() throws {
        for splits in ["42", #""text""#, #"["A","B"]"#] {
            let json = #"{"projectOrder":["/a"],"expandOverrides":{"/a":true},"openSections":["more"],"splits":\#(splits)}"#
            defaults.set(Data(json.utf8), forKey: SidebarState.key)
            let state = SidebarState(defaults: defaults)
            XCTAssertEqual(state.projectOrder, ["/a"], "splits: \(splits)")
            XCTAssertEqual(state.expandOverrides, ["/a": true], "splits: \(splits)")
            XCTAssertTrue(state.isOpen(.more), "splits: \(splits)")
            XCTAssertTrue(state.projectsWithSplits.isEmpty, "splits: \(splits)")
            let stored = try storedObject()["splits"]
            XCTAssertTrue(stored == nil || stored is [String: Any],
                          "the unreadable field is rewritten out of the file, not left as \(String(describing: stored)); splits: \(splits)")
        }
    }

    func testTornOffWindowsRoundTrip() {
        let frame = TornOffFrame(x: 1, y: 2, w: 720, h: 460)
        let state = SidebarState(defaults: defaults)
        state.setTornOff(TornOff().adding(.terminal("A"), frame: frame).adding(.split("/p"), frame: frame))
        XCTAssertEqual(SidebarState(defaults: defaults).tornOff.windows.map(\.item), [.terminal("A"), .split("/p")])
        XCTAssertEqual(SidebarState(defaults: defaults).tornOff.frame(of: .terminal("A")), frame)
    }

    func testAFileWithoutWindowsLoadsNone() {
        let json = #"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[]}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertTrue(state.tornOff.isEmpty)
        XCTAssertEqual(state.projectOrder, ["/a"], "the file itself still loads")
    }

    /// One unreadable entry costs only itself, and the file is rewritten without it.
    func testAnUnreadableWindowEntryIsDroppedAndRewritten() throws {
        let good = #"{"item":{"terminal":{"_0":"A"}},"frame":{"x":1,"y":2,"w":3,"h":4}}"#
        let json = #"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[],"windows":[\#(good),{"item":42}]}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.tornOff.windows.map(\.item), [.terminal("A")])
        XCTAssertEqual(state.projectOrder, ["/a"], "the rest of the state still loads")
        XCTAssertEqual((try storedObject()["windows"] as? [Any])?.count, 1, "the bad entry is rewritten out of the file")
    }

    /// Two entries for one item are one window: the first one's frame stays, and the file is rewritten
    /// without the other.
    func testDuplicateStoredWindowsLoadOnceAndTheFileIsRewrittenWithoutTheDuplicate() throws {
        let first = #"{"item":{"terminal":{"_0":"A"}},"frame":{"x":1,"y":2,"w":3,"h":4}}"#
        let second = #"{"item":{"terminal":{"_0":"A"}},"frame":{"x":5,"y":6,"w":7,"h":8}}"#
        let json = #"{"projectOrder":["/a"],"expandOverrides":{},"openSections":[],"windows":[\#(first),\#(second)]}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)
        XCTAssertEqual(state.tornOff.windows.map(\.item), [.terminal("A")])
        XCTAssertEqual(state.tornOff.frame(of: .terminal("A")), TornOffFrame(x: 1, y: 2, w: 3, h: 4))
        XCTAssertEqual((try storedObject()["windows"] as? [Any])?.count, 1, "the duplicate is rewritten out of the file")
    }

    /// A split window is stored by project path. One saved under a spelling that is not the canonical one
    /// (a symlink) loads under the canonical one, where `projectsWithSplits` and the prune look for it, and
    /// the file is rewritten with it. The same folder under two spellings is one window.
    func testAStoredSplitWindowPathLoadsCanonicalAndIsRewritten() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-sidebar-windows-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
        let symlink = tempDir.appendingPathComponent("link_to_proj")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)
        let canonical = ProjectPath.canonical(realFolder.path)
        XCTAssertNotEqual(symlink.path, canonical, "the test needs a spelling that is not canonical")

        func window(_ project: String, x: Int) -> String {
            #"{"item":{"split":{"_0":"\#(project)"}},"frame":{"x":\#(x),"y":2,"w":3,"h":4}}"#
        }
        let json = #"{"projectOrder":[],"expandOverrides":{},"openSections":[],"windows":[\#(window(symlink.path, x: 1)),\#(window(canonical, x: 9))]}"#
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)

        XCTAssertEqual(state.tornOff.windows.map(\.item), [.split(canonical)])
        XCTAssertEqual(state.tornOff.frame(of: .split(canonical)), TornOffFrame(x: 1, y: 2, w: 3, h: 4), "the first spelling's frame stays")
        let stored = try XCTUnwrap(try storedObject()["windows"] as? [[String: Any]])
        XCTAssertEqual(stored.count, 1)
        let storedItem = try XCTUnwrap(stored.first?["item"] as? [String: Any])
        let storedSplit = try XCTUnwrap(storedItem["split"] as? [String: Any])
        XCTAssertEqual(storedSplit["_0"] as? String, canonical, "the file holds the canonical path")
    }

    /// A `windows` value of the wrong type costs the windows, not the rest of the sidebar state.
    func testAWindowsFieldOfTheWrongTypeLoadsTheRestOfTheState() throws {
        for windows in ["42", #""text""#, #"{"item":1}"#] {
            let json = #"{"projectOrder":["/a"],"expandOverrides":{"/a":true},"openSections":["more"],"windows":\#(windows)}"#
            defaults.set(Data(json.utf8), forKey: SidebarState.key)
            let state = SidebarState(defaults: defaults)
            XCTAssertEqual(state.projectOrder, ["/a"], "windows: \(windows)")
            XCTAssertEqual(state.expandOverrides, ["/a": true], "windows: \(windows)")
            XCTAssertTrue(state.isOpen(.more), "windows: \(windows)")
            XCTAssertTrue(state.tornOff.isEmpty, "windows: \(windows)")
            XCTAssertNil(try storedObject()["windows"], "the unreadable field is rewritten out of the file; windows: \(windows)")
        }
    }

    /// The projects holding a split in the saved file, read back without going through `SidebarState`.
    private func storedSplitProjects() throws -> [String] {
        ((try storedObject()["splits"] as? [String: Any]) ?? [:]).keys.sorted()
    }

    private func storedObject() throws -> [String: Any] {
        let data = try XCTUnwrap(defaults.data(forKey: SidebarState.key))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testSavedDataKeyedByTwoSpellingsLoadsAsOneKeyWithFirstOccurrencesOrderAndOverrides() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-sidebar-canonical-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let symlink = tempDir.appendingPathComponent("link_to_proj")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        let path1 = symlink.path
        let path2 = realFolder.path
        let canonical = ProjectPath.canonical(realFolder.path)

        let json = """
        {
            "projectOrder": ["\(path1)", "\(path2)"],
            "expandOverrides": {"\(path1)": false, "\(path2)": true},
            "openSections": [],
            "boardViewports": {
                "\(path1)": {"originX": 10, "originY": 20, "zoom": 1.0, "lens": "all"},
                "\(path2)": {"originX": 30, "originY": 40, "zoom": 2.0, "lens": "all"}
            }
        }
        """
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        let state = SidebarState(defaults: defaults)

        XCTAssertEqual(state.projectOrder, [canonical])
        XCTAssertEqual(state.expandOverrides, [canonical: false])
        XCTAssertEqual(state.boardViewport(for: path1)?.originX, 10)
        XCTAssertEqual(state.boardViewport(for: path2)?.originX, 10)
    }

    func testMergedSidebarStateIsSavedBackToUserDefaults() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-test-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let symlink = tempDir.appendingPathComponent("link_to_proj")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        let path1 = symlink.path
        let path2 = realFolder.path

        let json = """
        {
            "projectOrder": ["\(path1)", "\(path2)"],
            "expandOverrides": {"\(path1)": false, "\(path2)": true},
            "openSections": []
        }
        """
        defaults.set(Data(json.utf8), forKey: SidebarState.key)
        _ = SidebarState(defaults: defaults)

        guard let savedData = defaults.data(forKey: SidebarState.key),
              let jsonDict = try JSONSerialization.jsonObject(with: savedData) as? [String: Any] else {
            XCTFail("No saved data found in defaults")
            return
        }

        let overrides = jsonDict["expandOverrides"] as? [String: Any]
        XCTAssertEqual(overrides?.count, 1)
        let order = jsonDict["projectOrder"] as? [String]
        XCTAssertEqual(order?.count, 1)
    }

    func testDeterministicMergeDetailViewportsAndOpenApps() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-test-det-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let linkA = tempDir.appendingPathComponent("a_link")
        let linkB = tempDir.appendingPathComponent("b_link")
        try FileManager.default.createSymbolicLink(at: linkA, withDestinationURL: realFolder)
        try FileManager.default.createSymbolicLink(at: linkB, withDestinationURL: realFolder)

        let canonical = ProjectPath.canonical(realFolder.path)
        let pathA = linkA.path
        let pathB = linkB.path
        XCTAssertTrue(pathA < pathB)

        // Case 1: When one raw key equals canonical, its value survives
        let json1 = """
        {
            "projectOrder": [],
            "expandOverrides": {},
            "openSections": [],
            "boardViewports": {
                "\(pathA)#engine": {"originX": 100, "originY": 0, "zoom": 1.0, "lens": "all"},
                "\(canonical)#engine": {"originX": 200, "originY": 0, "zoom": 1.0, "lens": "all"}
            },
            "openApps": {
                "\(pathA)": [{"folder": "/sub/a", "name": "A"}],
                "\(canonical)": [{"folder": "/sub/canon", "name": "Canon"}]
            }
        }
        """
        defaults.set(Data(json1.utf8), forKey: SidebarState.key)
        let state1 = SidebarState(defaults: defaults)
        XCTAssertEqual(state1.boardViewport(for: "\(canonical)#engine")?.originX, 200)
        XCTAssertEqual(state1.openApps(in: canonical).first?.name, "Canon")

        // Case 2: When neither raw key equals canonical, the one whose raw key sorts first survives
        let json2 = """
        {
            "projectOrder": [],
            "expandOverrides": {},
            "openSections": [],
            "boardViewports": {
                "\(pathB)#engine": {"originX": 300, "originY": 0, "zoom": 1.0, "lens": "all"},
                "\(pathA)#engine": {"originX": 400, "originY": 0, "zoom": 1.0, "lens": "all"}
            },
            "openApps": {
                "\(pathB)": [{"folder": "/sub/b", "name": "B"}],
                "\(pathA)": [{"folder": "/sub/a", "name": "A"}]
            }
        }
        """
        defaults.set(Data(json2.utf8), forKey: SidebarState.key)
        let state2 = SidebarState(defaults: defaults)
        XCTAssertEqual(state2.boardViewport(for: "\(canonical)#engine")?.originX, 400)
        XCTAssertEqual(state2.openApps(in: canonical).first?.name, "A")
    }
}
