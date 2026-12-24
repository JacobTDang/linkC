import XCTest
@testable import LinkCKit

/// The project tree with git worktrees in it: a worktree's rows sit under its repo's project.
final class SidebarWorktreeTests: XCTestCase {
    private let places = [
        "/p/app/.worktrees/fix": WorktreePlace(repo: "/p/app", top: "/p/app/.worktrees/fix"),
        "/far/perf": WorktreePlace(repo: "/p/app", top: "/far/perf"),
        "/far/perf/Kit": WorktreePlace(repo: "/p/app", top: "/far/perf"),
    ]

    private func input(_ id: String, _ cwd: String, tone: SessionRowStatus.Tone = .quiet, adopted: Bool = false) -> SidebarModel.Input {
        SidebarModel.Input(
            session: Session(id: id, cwd: cwd, title: URL(fileURLWithPath: cwd).lastPathComponent, adoptedTerminal: adopted),
            title: "title-\(id)", status: SessionRowStatus(text: "", tone: tone))
    }

    private func build(_ inputs: [SidebarModel.Input], shells: [ShellRow] = [], filed: [String: String] = [:], order: [String] = [],
                       overrides: [String: Bool] = [:], selected: String? = nil) -> (projects: [SidebarProject], unfiled: [ShellRow]) {
        SidebarModel.projects(inputs: inputs, shells: shells, filed: filed, order: order, expandOverrides: overrides,
                              selectedId: selected, worktrees: places)
    }

    private func shell(_ id: String, _ cwd: String) -> ShellRow { ShellRow(id: id, cwd: cwd, title: id, state: .running) }

    func testAWorktreesSessionsSitUnderTheirRepoAfterItsOwn() throws {
        let out = build([input("w", "/p/app/.worktrees/fix"), input("a", "/p/app"), input("z", "/p/zoo"), input("f", "/far/perf")]).projects
        XCTAssertEqual(out.map(\.path), ["/p/app", "/p/zoo"])
        let app = try XCTUnwrap(out.first)
        XCTAssertEqual(app.sessions.map(\.id), ["a"])
        XCTAssertEqual(app.worktrees.map(\.path), ["/p/app/.worktrees/fix", "/far/perf"])
        XCTAssertEqual(app.worktrees.map(\.name), ["fix", "perf"])
        XCTAssertEqual(app.worktrees.map { $0.sessions.map(\.id) }, [["w"], ["f"]])
        XCTAssertEqual(app.rowCount, 3, "its lines for worktrees are not rows")
        XCTAssertNil(app.worktrees[0].sessions[0].filedUnder, "it is at home there")
    }

    func testAWorktreeWithNoSessionInItsRepoIsStillUnderTheReposName() {
        let out = build([input("w", "/far/perf")]).projects
        XCTAssertEqual(out.map(\.path), ["/p/app"])
        XCTAssertEqual(out[0].name, "app")
        XCTAssertEqual(out[0].sessions, [])
        XCTAssertEqual(out[0].worktrees.map(\.name), ["perf"])
    }

    func testAFolderInsideAWorktreeIsNamedByBoth() {
        XCTAssertEqual(build([input("k", "/far/perf/Kit")]).projects[0].worktrees.map(\.name), ["perf/Kit"])
    }

    func testAPlainSubfolderIsAProjectOfItsOwn() {
        XCTAssertEqual(build([input("a", "/p/app"), input("s", "/p/app/Sources")]).projects.map(\.path), ["/p/app", "/p/app/Sources"])
    }

    // MARK: - Order and collapse

    func testARepoKeepsItsOwnPlace() {
        let out = build([input("w", "/far/perf"), input("z", "/p/zoo")], order: ["/p/zoo", "/p/app", "/far/perf"]).projects
        XCTAssertEqual(out.map(\.path), ["/p/zoo", "/p/app"])
    }

    func testARepoNeverOpenedTakesItsWorktreesPlace() {
        let out = build([input("z", "/p/zoo"), input("w", "/far/perf")], order: ["/far/perf", "/p/zoo"]).projects
        XCTAssertEqual(out.map(\.path), ["/p/app", "/p/zoo"])
    }

    func testCollapseIsTheReposAndTheSelectionInAWorktreeOpensIt() {
        let inputs = [input("w", "/far/perf")]
        XCTAssertFalse(build(inputs).projects[0].isExpanded)
        XCTAssertTrue(build(inputs, selected: "w").projects[0].isExpanded)
        XCTAssertFalse(build(inputs, overrides: ["/p/app": false], selected: "w").projects[0].isExpanded)
    }

    func testAProjectSpeaksForItsWorktrees() {
        let project = build([input("a", "/p/app"), input("w", "/far/perf", tone: .attention)]).projects[0]
        XCTAssertEqual(project.dot, .attention)
        XCTAssertEqual(project.wantsYou, 1, "a collapsed project says that a worktree's session needs you")
    }

    func testStopAllReachesTheWorktreesButNoTerminalOfTheUsers() {
        let project = build([input("a", "/p/app"), input("w", "/far/perf"), input("t", "/far/perf", adopted: true)]).projects[0]
        XCTAssertEqual(project.launchedSessions, ["a", "w"])
        XCTAssertEqual(project.worktrees[0].launchedSessions, ["w"])
        XCTAssertEqual(build([input("t", "/far/perf", adopted: true)]).projects[0].launchedSessions, [])
    }

    // MARK: - Terminals

    func testATerminalInAWorktreeSitsInItWhileTheRepoShows() {
        let terminal = shell("t", "/p/app/.worktrees/fix")
        let out = build([input("a", "/p/app")], shells: [terminal])
        XCTAssertEqual(out.projects[0].worktrees.map(\.name), ["fix"])
        XCTAssertEqual(out.projects[0].worktrees[0].terminals.map(\.id), ["t"])
        XCTAssertEqual(out.projects[0].rowCount, 2)
        XCTAssertTrue(out.unfiled.isEmpty)

        XCTAssertEqual(build([], shells: [terminal]).unfiled.map(\.id), ["t"], "a terminal alone makes no project, there as in the repo's folder")
    }

    func testATerminalDeeperInAWorktreeIsUnfiledAsInAnyProject() {
        XCTAssertEqual(build([input("w", "/far/perf")], shells: [shell("t", "/far/perf/Kit")]).unfiled.map(\.id), ["t"])
    }

    func testATerminalFiledUnderAWorktreeStaysThere() {
        let out = build([], shells: [shell("t", "/tmp")], filed: ["t": "/far/perf"])
        XCTAssertEqual(out.projects.map(\.path), ["/p/app"])
        XCTAssertEqual(out.projects[0].worktrees[0].terminals.map(\.id), ["t"])
    }
}
