import XCTest
@testable import LinkCKit

/// Which project a session in a git worktree is shown under, and when that project's auto-accept covers it.
final class WorktreePlaceTests: XCTestCase {
    private let fix = WorktreePlace(repo: "/p/app", top: "/p/app/.worktrees/fix")

    private func session(_ cwd: String, home: String? = nil, adopted: Bool = false) -> Session {
        Session(id: "s", cwd: cwd, title: "t", adoptedTerminal: adopted,
                origin: home.map { SessionOrigin(role: .worker, taskId: "T", parentSessionId: nil, homeProject: $0) })
    }

    func testAPlaceIsNamedAfterItsWorktreeAndTheFolderInIt() {
        XCTAssertEqual(fix.name(of: "/p/app/.worktrees/fix"), "fix")
        XCTAssertEqual(fix.name(of: "/p/app/.worktrees/fix/Sources/Kit"), "fix/Sources/Kit")
    }

    // MARK: - What is known about each folder

    func testGitsAnswerWinsOverWhatWasRemembered() {
        let known = WorktreePlace.known(
            remembered: ["/w/one": WorktreePlace(repo: "/old", top: "/w/one"), "/w/two": WorktreePlace(repo: "/old", top: "/w/two")],
            roots: ["/w/one": .repo("/p/app", worktree: "/w/one"), "/w/two": .repo("/w/two")], sessions: [])
        XCTAssertEqual(known, ["/w/one": WorktreePlace(repo: "/p/app", top: "/w/one")], "a folder that is no worktree any more is its own project")
    }

    /// So a row does not jump between groups at launch, or while git fails.
    func testARememberedPlaceHoldsUntilGitAnswers() {
        let remembered = ["/w/one": fix, "/w/two": fix]
        XCTAssertEqual(WorktreePlace.known(remembered: remembered, roots: ["/w/two": .failed("busy")], sessions: []), remembered)
    }

    func testAWorkerInAWorktreeLinkCMadeStartsUnderItsProject() {
        let worker = session("/w/one", home: "/p/app")
        XCTAssertEqual(WorktreePlace.known(remembered: [:], roots: [:], sessions: [worker]),
                       ["/w/one": WorktreePlace(repo: "/p/app", top: "/w/one")])
        XCTAssertEqual(WorktreePlace.known(remembered: [:], roots: ["/w/one": .repo("/w/one")], sessions: [worker]), [:],
                       "git's answer wins")
    }

    // MARK: - Auto-accept

    private func accepts(_ session: Session, listedIn project: String? = nil, _ root: RepoRoots.Root?, on: Set<String>) -> Bool {
        AutoAccept.covers(session, listedIn: project ?? session.cwd, root: root) { on.contains($0) }
    }

    func testAProjectsAutoAcceptCoversItsWorktrees() {
        XCTAssertTrue(accepts(session("/p/app"), .repo("/p/app"), on: ["/p/app"]))
        XCTAssertTrue(accepts(session("/p/app/.worktrees/fix"), .repo("/p/app", worktree: "/p/app/.worktrees/fix"), on: ["/p/app"]))
        XCTAssertTrue(accepts(session("/far/fix"), .repo("/p/app", worktree: "/far/fix"), on: ["/p/app"]), "wherever the worktree is")
        XCTAssertTrue(accepts(session("/far/fix/Sources"), .repo("/p/app", worktree: "/far/fix"), on: ["/p/app"]))
        XCTAssertFalse(accepts(session("/far/fix"), .repo("/p/app", worktree: "/far/fix"), on: ["/p/other"]))
    }

    func testAWorktreeGitHasNotNamedIsLeftToTheUser() {
        let inside = session("/p/app/.worktrees/fix", home: "/p/app")
        XCTAssertFalse(accepts(inside, nil, on: ["/p/app"]), "git has not answered, and neither the path nor linkC's own note counts")
        XCTAssertFalse(accepts(inside, .failed("dubious ownership"), on: ["/p/app"]))
    }

    func testAnotherRepoInsideTheProjectIsNotCovered() {
        XCTAssertFalse(accepts(session("/p/app/vendor/lib"), .repo("/p/app/vendor/lib"), on: ["/p/app"]))
        XCTAssertFalse(accepts(session("/p/app/.worktrees/lib"), .repo("/p/lib", worktree: "/p/app/.worktrees/lib"), on: ["/p/app"]),
                       "another repo's worktree, kept in this project's folder")
    }

    func testASubfolderIsStillAProjectOfItsOwn() {
        XCTAssertFalse(accepts(session("/p/app/Sources"), .repo("/p/app"), on: ["/p/app"]))
    }

    /// Set before projects covered their worktrees: it keeps covering that folder, and only that.
    func testAnOnSetOnAWorktreeItselfStillHoldsForItAlone() {
        XCTAssertTrue(accepts(session("/far/fix"), .repo("/p/app", worktree: "/far/fix"), on: ["/far/fix"]))
        XCTAssertFalse(accepts(session("/p/app"), .repo("/p/app"), on: ["/far/fix"]))
        XCTAssertFalse(accepts(session("/far/two"), .repo("/p/app", worktree: "/far/two"), on: ["/far/fix"]))
    }

    func testATerminalTheUserStartedAnAgentInIsNotCoveredByTheRepo() {
        XCTAssertFalse(accepts(session("/far/fix", adopted: true), .repo("/p/app", worktree: "/far/fix"), on: ["/p/app"]))
    }
}
