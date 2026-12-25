import XCTest
@testable import LinkCKit

/// A mod's tab as a member of a project's split, beside its terminals: it counts as a pane, it is never the
/// selection (only a terminal is), and it leaves the split when its mod no longer draws it, except while
/// linkC has not loaded the mods yet.
final class SplitModTabTests: XCTestCase {
    private let project = ProjectPath.canonical(NSTemporaryDirectory())
    private let roblox = ProjectTabs.modTabID(surfaceID: "repo:/p/roblox-automation/progress#tab#roblox")

    func testModAndAppTabsAreSplittableBesideTerminals() {
        let tabs = [
            ProjectTab(id: "board:/p", kind: .board, title: "Board", isWorking: false),
            ProjectTab(id: "split:/p", kind: .split, title: "Split", isWorking: false),
            ProjectTab(id: "A", kind: .agent(.claude), title: "a", isWorking: false),
            ProjectTab(id: "T", kind: .terminal, title: "t", isWorking: false),
            ProjectTab(id: "app:/p#/f", kind: .app, title: "App", isWorking: false),
            ProjectTab(id: roblox, kind: .mod, title: "Roblox", isWorking: false),
        ]
        XCTAssertEqual(ProjectTabs.splittableIDs(tabs), ["A", "T", "app:/p#/f", roblox])
        XCTAssertEqual(ProjectTabs.terminalIDs(tabs), ["A", "T"], "a mod tab is still not a terminal")
        XCTAssertTrue(ProjectTabs.isModTab(roblox))
        XCTAssertFalse(ProjectTabs.isModTab("A"))
    }

    func testAppAndTerminalCreateSplitAndClosingAppRemovesIt() throws {
        let app = OpenApp(folder: project, name: "Practice")
        let id = ProjectTabs.appTabID(project: project, folder: project)
        let terminal = Session(id: "A", cwd: project, title: "Terminal")
        let split = try ProjectSplit.dropping(id, onto: "A", edge: .right, into: nil, splittable: ["A", id])
        let tabs = ProjectTabs.tabs(project: project, sessions: [terminal], shells: [], titles: [:],
                                    openApps: [app], split: split, boardAdded: false)
        XCTAssertEqual(split.members, ["A", id])
        XCTAssertTrue(tabs.contains { $0.kind == .split })
        XCTAssertEqual(ProjectTabs.terminalIDs(tabs), ["A"])
        let closed = ProjectTabs.tabs(project: project, sessions: [terminal], shells: [], titles: [:],
                                      split: split, boardAdded: false)
        XCTAssertFalse(closed.contains { $0.kind == .split })
    }

    func testASessionAndAModTabMakeASplitTab() {
        let a = Session(id: "A", cwd: project, title: "a")
        let tabs = ProjectTabs.tabs(project: project, sessions: [a], shells: [], titles: [:],
                                    modTabs: [(id: roblox, title: "Roblox")],
                                    split: ProjectSplit(members: ["A", roblox], focused: "A"), boardAdded: true)
        XCTAssertEqual(tabs.map(\.id), [ProjectTabs.boardID(canonical: project), ProjectTabs.splitID(canonical: project), "A", roblox])
    }

    func testAModTabItsModNoLongerDrawsLeavesTheGrid() {
        let a = Session(id: "A", cwd: project, title: "a")
        let tabs = ProjectTabs.tabs(project: project, sessions: [a], shells: [], titles: [:],
                                    split: ProjectSplit(members: ["A", roblox], focused: "A"), boardAdded: true)
        XCTAssertFalse(tabs.contains { $0.kind == .split }, "the mod is off, reloading or declined: one live pane is no grid")
    }

    func testATerminalDroppedOnAModTabStartsASplitAndAModTabDroppedOnATerminalJoinsIt() throws {
        let started = try ProjectSplit.dropping("A", onto: roblox, edge: .left, into: nil, splittable: ["A", "B", roblox])
        XCTAssertEqual(started.members, ["A", roblox])
        let joined = try ProjectSplit.dropping(roblox, onto: "B", edge: .right, into: nil, splittable: ["A", "B", roblox])
        XCTAssertEqual(joined.members, ["B", roblox])
    }

    func testAModTabDroppedOnATerminalsEdgeSplitsOnlyThatPane() throws {
        let split = ProjectSplit(layout: .node(axis: .horizontal, children: [.leaf("A"), .leaf("B")], shares: [0.3, 0.7]),
                                 focused: "A")
        let joined = try ProjectSplit.dropping(roblox, onto: "B", edge: .bottom, into: split, splittable: ["A", "B", roblox])
        XCTAssertEqual(joined.layout, .node(axis: .horizontal, children: [
            .leaf("A"),
            .node(axis: .vertical, children: [.leaf("B"), .leaf(roblox)], shares: [0.5, 0.5]),
        ], shares: [0.3, 0.7]), "A keeps its size; B gives the mod tab half its pane")
    }

    func testAModTabLeavingGivesItsRoomToItsSiblingAndKeepsTheOthersSizes() {
        let split = ProjectSplit(layout: .node(axis: .horizontal, children: [
            .leaf("A"),
            .node(axis: .vertical, children: [.leaf("B"), .leaf(roblox)], shares: [0.5, 0.5]),
        ], shares: [0.3, 0.7]), focused: roblox)
        XCTAssertEqual(split.pruned(keeping: ["A", "B"], modTabsKnown: false).layout, split.layout,
                       "the mods have not loaded: the layout stays as built")
        let pruned = split.pruned(keeping: ["A", "B"], modTabsKnown: true)
        XCTAssertEqual(pruned.layout, .node(axis: .horizontal, children: [.leaf("A"), .leaf("B")], shares: [0.3, 0.7]))
        XCTAssertEqual(pruned.focused, "B", "the pane beside it")
    }

    // MARK: - The selection is a terminal

    func testShowingASplitWhoseFocusIsTheModTabSelectsATerminalPane() {
        let split = ProjectSplit(members: ["A", roblox, "B"], focused: roblox)
        let live: Set<String> = ["A", "B", roblox]
        XCTAssertEqual(split.selectionTarget(in: live, selectable: { !ProjectTabs.isModTab($0) }), "B", "the terminal beside it")
        XCTAssertEqual(ProjectSplit(members: [roblox, "B"], focused: "B").selectionTarget(in: live, selectable: { !ProjectTabs.isModTab($0) }), "B")
        XCTAssertNil(ProjectSplit(members: [roblox, roblox + "2"]).selectionTarget(in: [roblox, roblox + "2"], selectable: { !ProjectTabs.isModTab($0) }),
                     "a split of mod tabs alone has no terminal to select")
    }

    func testARepairNeverSelectsTheModTab() {
        let split = ProjectSplit(members: [roblox, "B", "C"], focused: roblox)
        let repair = split.repair(selected: "elsewhere", liveIDs: ["B", "C", roblox, "elsewhere"], selectable: { !ProjectTabs.isModTab($0) })
        XCTAssertTrue(repair.keepsGrid)
        XCTAssertEqual(repair.select, "B")
        let left = ProjectSplit(members: [roblox, "B"], focused: "B").removing("B")
            .repair(selected: "B", liveIDs: ["B", roblox], selectable: { !ProjectTabs.isModTab($0) })
        XCTAssertFalse(left.keepsGrid)
        XCTAssertNil(left.select, "the mod tab left alone is not selected: the selection stays on the terminal")
    }

    func testARepairWithoutARuleTreatsEveryMemberAsSelectableAsBefore() {
        let split = ProjectSplit(members: ["A", "B"], focused: "B")
        XCTAssertEqual(split.repair(selected: "x", liveIDs: ["A", "B"]).select, "B")
    }

    // MARK: - Pruning

    func testAModTabIsKeptWhileTheModsHaveNotLoadedAndDroppedOnceTheyHave() {
        let split = ProjectSplit(members: ["A", roblox, "B"], focused: roblox)
        let early = split.pruned(keeping: ["A", "B"], modTabsKnown: false)
        XCTAssertEqual(early.members, ["A", roblox, "B"], "linkC has not loaded its mods yet: the tab may still come")
        XCTAssertEqual(early.focused, roblox)
        let loaded = split.pruned(keeping: ["A", "B"], modTabsKnown: true)
        XCTAssertEqual(loaded.members, ["A", "B"], "its mod is gone, off or declined: the pane goes")
        XCTAssertEqual(loaded.focused, "B", "the pane beside it")
        XCTAssertEqual(ProjectSplit(members: ["A", "GONE"]).pruned(keeping: ["A"], modTabsKnown: false).members, ["A"],
                       "a terminal that ended is dropped whatever the mods are doing")
    }

    func testAStoredSplitWithAModTabRoundTrips() throws {
        let split = ProjectSplit(members: ["A", roblox], focused: roblox)
        let decoded = try JSONDecoder().decode(ProjectSplit.self, from: JSONEncoder().encode(split))
        XCTAssertEqual(decoded, split)
    }
}

/// What the split needs from the mod host: whether its mods have loaded, so a mod tab is not judged gone
/// before its mod has had the chance to draw it.
@MainActor
final class ModHostLoadedTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    func testTheHostSaysWhenItHasLoadedItsMods() async throws {
        try harness.writeMod("tabs", permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => []) }
        """)
        let host = try harness.makeHost()
        XCTAssertFalse(host.hasLoaded)
        await host.start(projects: [])
        XCTAssertTrue(host.hasLoaded)
        XCTAssertEqual(host.surfaces(.tab, project: nil).count, 1)
    }
}
