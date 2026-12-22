import XCTest
@testable import LinkCKit

/// Finding or making the worktree a delegated task runs in: first with the git commands scripted, so the
/// exact commands and every refusal are pinned, then against real git, so the commands are known to work.
final class GitWorktreesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-worktrees-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Scripted git

    /// What the scripted commands were asked, and what each answers. A command nothing answers fails the test.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [[String]] = []
        var answer: @Sendable ([String]) -> ProcessResult?

        init(answer: @escaping @Sendable ([String]) -> ProcessResult? = { _ in nil }) { self.answer = answer }

        var calls: [[String]] { lock.withLock { seen } }
        var worktreeAdds: [[String]] { calls.filter { $0.starts(with: ["worktree", "add"]) } }

        func run(_ args: [String], in folder: URL) throws -> ProcessResult {
            lock.withLock { seen.append(args) }
            if let result = answer(args) { return result }
            throw LinkCError.process("unscripted git \(args.joined(separator: " "))")
        }
    }

    private static func ok(_ stdout: String = "") -> ProcessResult { ProcessResult(status: 0, stdout: stdout, stderr: "") }
    private static func failed(_ status: Int32, _ stderr: String = "") -> ProcessResult {
        ProcessResult(status: status, stdout: "", stderr: stderr)
    }

    /// A repository where `feat/x` does not exist yet.
    private func repoAnswers(
        branchExists: Bool = false, addFails: String? = nil, listing: String = "worktree /repo\nHEAD abc\nbranch refs/heads/main\n"
    ) -> @Sendable ([String]) -> ProcessResult? {
        { args in
            switch args.first {
            case "check-ref-format": return Self.ok()
            case "rev-parse" where args.contains("--show-toplevel"): return Self.ok("/repo\n")
            case "rev-parse" where args.contains("--verify"): return branchExists ? Self.ok("abc\n") : Self.failed(1)
            case "worktree" where args.starts(with: ["worktree", "list"]): return Self.ok(listing)
            case "worktree": return addFails.map { Self.failed(128, $0) } ?? Self.ok()
            default: return nil
            }
        }
    }

    private let root = "/repo"

    private func subject(
        _ script: Script, git: ScriptedGit = ScriptedGit(heads: ["a"]), taken: Set<String> = []
    ) -> GitWorktrees {
        GitWorktrees(git: git, run: { try script.run($0, in: $1) }, pathExists: { taken.contains($0) })
    }

    func testANewBranchGetsAWorktreeUnderTheProjectStartedFromHead() throws {
        let script = Script(answer: repoAnswers())

        let placed = try subject(script).provide(branch: "feat/x", base: nil, in: root)

        XCTAssertEqual(script.worktreeAdds, [["worktree", "add", "-b", "feat/x", "/repo/.worktrees/feat-x", "HEAD"]])
        XCTAssertEqual(placed, ProvidedWorktree(path: ProjectPath.canonical("/repo/.worktrees/feat-x"), created: true))
    }

    func testANewBranchStartsAtTheBaseWhenOneIsGiven() throws {
        let script = Script(answer: repoAnswers())

        _ = try subject(script).provide(branch: "feat/x", base: "origin/main", in: root)

        XCTAssertEqual(script.worktreeAdds, [["worktree", "add", "-b", "feat/x", "/repo/.worktrees/feat-x", "origin/main"]])
    }

    func testAnExistingBranchWithNoWorktreeIsCheckedOutWithoutMakingANewOne() throws {
        let script = Script(answer: repoAnswers(branchExists: true))

        let placed = try subject(script).provide(branch: "feat/x", base: nil, in: root)

        XCTAssertEqual(script.worktreeAdds, [["worktree", "add", "/repo/.worktrees/feat-x", "feat/x"]])
        XCTAssertTrue(placed.created)
    }

    func testABranchAlreadyCheckedOutInAWorktreeIsUsedWhereItIs() throws {
        let script = Script(answer: repoAnswers(branchExists: true))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["feat/x"] = URL(fileURLWithPath: "/elsewhere/custom")

        let placed = try subject(script, git: git).provide(branch: "feat/x", base: nil, in: root)

        XCTAssertTrue(script.worktreeAdds.isEmpty, "nothing is made when the branch already has a worktree")
        XCTAssertEqual(placed, ProvidedWorktree(path: ProjectPath.canonical("/elsewhere/custom"), created: false))
        XCTAssertEqual(git.worktreeLookups.map(\.path), ["/repo"], "the lookup runs in the project")
    }

    func testABranchCheckedOutInTheProjectRootIsRefused() {
        let script = Script(answer: repoAnswers(branchExists: true))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["main"] = URL(fileURLWithPath: "/repo")

        XCTAssertThrowsError(try subject(script, git: git).provide(branch: "main", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInProjectRoot(branch: "main", root: ProjectPath.canonical(root)))
            XCTAssertTrue($0.localizedDescription.contains("project root"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testAPathTakenBySomethingElseIsRefusedNamingThePath() {
        let script = Script(answer: repoAnswers())

        XCTAssertThrowsError(try subject(script, taken: ["/repo/.worktrees/feat-x"]).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .pathTaken(path: "/repo/.worktrees/feat-x", branch: "feat/x"))
            XCTAssertTrue($0.localizedDescription.contains("/repo/.worktrees/feat-x"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testAFailedWorktreeAddIsRefusedWithGitsOwnWords() {
        let script = Script(answer: repoAnswers(addFails: "fatal: invalid reference: nope\n"))

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: "nope", in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .gitFailed(command: "git worktree add", status: 128, stderr: "fatal: invalid reference: nope"))
            XCTAssertTrue($0.localizedDescription.contains("fatal: invalid reference: nope"), $0.localizedDescription)
        }
    }

    func testABaseForABranchThatExistsIsRefusedRatherThanIgnored() {
        let script = Script(answer: repoAnswers(branchExists: true))

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: "main", in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .baseForExistingBranch(base: "main", branch: "feat/x"))
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testABaseForABranchAlreadyInAWorktreeIsRefusedToo() {
        let script = Script(answer: repoAnswers(branchExists: true))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["feat/x"] = URL(fileURLWithPath: "/elsewhere/custom")

        XCTAssertThrowsError(try subject(script, git: git).provide(branch: "feat/x", base: "main", in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .baseForExistingBranch(base: "main", branch: "feat/x"))
        }
    }

    func testAFolderThatIsNoRepositoryIsRefused() {
        let script = Script(answer: { args in
            switch args.first {
            case "check-ref-format": return Self.ok()
            case "rev-parse": return Self.failed(128, "fatal: not a git repository (or any of the parent directories): .git")
            default: return nil
            }
        })

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .notARepository(root))
            XCTAssertTrue($0.localizedDescription.contains("not a git repository"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testABranchNameGitWouldNotAcceptIsRefusedBeforeAnyGitChange() {
        let script = Script(answer: { args in args.first == "check-ref-format" ? Self.failed(1) : Self.ok() })

        XCTAssertThrowsError(try subject(script).provide(branch: "bad name", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .invalidBranch("bad name"))
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testANameOrBaseThatReadsAsAnOptionIsRefusedWithoutAskingGit() {
        let script = Script()

        XCTAssertThrowsError(try subject(script).provide(branch: "--detach", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .invalidBranch("--detach"))
        }
        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: "-f", in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .invalidBase("-f"))
        }
        XCTAssertThrowsError(try subject(script).provide(branch: "  ", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .invalidBranch(""))
        }
        XCTAssertTrue(script.calls.isEmpty)
    }

    func testAGitErrorFromTheWorktreeLookupIsNotHidden() {
        let script = Script(answer: repoAnswers())
        let git = ScriptedGit(heads: ["a"])
        git.worktreeError = LinkCError.process("the worktree for feat/x at /gone is missing")

        XCTAssertThrowsError(try subject(script, git: git).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertTrue($0.localizedDescription.contains("/gone is missing"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    // MARK: - Where the worktree goes: the repository's main checkout, not the caller's folder

    func testAWorktreeGoesUnderTheMainCheckoutWhenTheCallerIsInAnotherWorktree() throws {
        let listing = "worktree /repo\nHEAD abc\nbranch refs/heads/main\n\nworktree /repo/.worktrees/x\nHEAD def\nbranch refs/heads/x\n"
        let script = Script(answer: repoAnswers(listing: listing))

        let placed = try subject(script).provide(branch: "feat/y", base: nil, in: "/repo/.worktrees/x")

        XCTAssertEqual(script.worktreeAdds, [["worktree", "add", "-b", "feat/y", "/repo/.worktrees/feat-y", "HEAD"]])
        XCTAssertEqual(placed.path, ProjectPath.canonical("/repo/.worktrees/feat-y"))
    }

    func testTheBranchTheMainCheckoutHasIsRefusedToACallerInAnotherWorktree() {
        let listing = "worktree /repo\nHEAD abc\nbranch refs/heads/main\n\nworktree /repo/.worktrees/x\nHEAD def\nbranch refs/heads/x\n"
        let script = Script(answer: repoAnswers(branchExists: true, listing: listing))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["main"] = URL(fileURLWithPath: "/repo")

        XCTAssertThrowsError(try subject(script, git: git).provide(branch: "main", base: nil, in: "/repo/.worktrees/x")) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInMainWorktree(branch: "main", root: ProjectPath.canonical("/repo")))
            XCTAssertTrue($0.localizedDescription.contains("main worktree"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.contains("/repo"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testTheBranchTheCallersOwnFolderHasIsStillRefused() {
        let listing = "worktree /repo\nHEAD abc\nbranch refs/heads/main\n\nworktree /repo/.worktrees/x\nHEAD def\nbranch refs/heads/x\n"
        let script = Script(answer: repoAnswers(branchExists: true, listing: listing))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["x"] = URL(fileURLWithPath: "/repo/.worktrees/x")

        XCTAssertThrowsError(try subject(script, git: git).provide(branch: "x", base: nil, in: "/repo/.worktrees/x")) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInProjectRoot(branch: "x", root: ProjectPath.canonical("/repo/.worktrees/x")))
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testARepositoryWhoseFirstCheckoutIsBareHasNowhereToPutAWorktree() {
        let script = Script(answer: repoAnswers(listing: "worktree /repo.git\nbare\n"))

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/y", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .bareRepository("/repo.git"))
            XCTAssertTrue($0.localizedDescription.contains("/repo.git"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    /// A bare repository keeps no checkout of its own, but its worktrees are found like any: only making one needs
    /// a main worktree to keep `.worktrees` in.
    func testABranchAlreadyInAWorktreeIsFoundEvenWhenTheRepositoryIsBare() throws {
        let listing = "worktree /repo.git\nbare\n\nworktree /wts/a\nHEAD abc\nbranch refs/heads/a\n\nworktree /wts/b\nHEAD abc\nbranch refs/heads/b\n"
        let script = Script(answer: repoAnswers(branchExists: true, listing: listing))
        let git = ScriptedGit(heads: ["a"])
        git.worktrees["b"] = URL(fileURLWithPath: "/wts/b")

        let placed = try subject(script, git: git).provide(branch: "b", base: nil, in: "/wts/a")

        XCTAssertEqual(placed, ProvidedWorktree(path: ProjectPath.canonical("/wts/b"), created: false))
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testAListingWithNoCheckoutInItIsRefusedNotGuessedAt() {
        let script = Script(answer: repoAnswers(listing: ""))

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/y", base: nil, in: root)) {
            guard case .gitFailed(let command, _, _)? = $0 as? WorktreeRefusal else { return XCTFail("\($0)") }
            XCTAssertEqual(command, "git worktree list --porcelain")
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    // MARK: - A git failure is reported as git's

    func testAGitFailureThatIsNotAMissingRepositoryIsReportedWithGitsWords() {
        let stderr = "fatal: detected dubious ownership in repository at '/repo'"
        let script = Script(answer: { args in
            switch args.first {
            case "check-ref-format": return Self.ok()
            case "rev-parse": return Self.failed(128, stderr + "\n")
            default: return nil
            }
        })

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .gitFailed(command: "git rev-parse --show-toplevel", status: 128, stderr: stderr))
            XCTAssertTrue($0.localizedDescription.contains("dubious ownership"), $0.localizedDescription)
            XCTAssertFalse($0.localizedDescription.contains("not a git repository"), $0.localizedDescription)
        }
        XCTAssertTrue(script.worktreeAdds.isEmpty)
    }

    func testAFailureWithNothingToSayIsReportedWithItsStatusNotAsAMissingRepository() {
        let script = Script(answer: { args in
            switch args.first {
            case "check-ref-format": return Self.ok()
            case "rev-parse": return Self.failed(1)
            default: return nil
            }
        })

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .gitFailed(command: "git rev-parse --show-toplevel", status: 1, stderr: ""))
        }
    }

    func testAFailureOfTheBranchNameCheckThatIsNotAnInvalidNameIsReportedAsGits() {
        let script = Script(answer: { args in args.first == "check-ref-format" ? Self.failed(129, "usage: git check-ref-format") : nil })

        XCTAssertThrowsError(try subject(script).provide(branch: "feat/x", base: nil, in: root)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .gitFailed(command: "git check-ref-format", status: 129, stderr: "usage: git check-ref-format"))
        }
    }

    // MARK: - Real git

    private func makeRepo() throws -> (url: URL, head: String) {
        let repo = tempDir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "base"], in: repo)
        return (repo, try runGit(["rev-parse", "HEAD"], in: repo))
    }

    func testRealGitMakesANewBranchAndItsWorktreeAtHead() throws {
        let (repo, head) = try makeRepo()

        let placed = try GitWorktrees().provide(branch: "feat/new-thing", base: nil, in: repo.path)

        XCTAssertEqual(placed.path, ProjectPath.canonical(repo.appendingPathComponent(".worktrees/feat-new-thing").path))
        XCTAssertTrue(placed.created)
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: URL(fileURLWithPath: placed.path)), head)
        XCTAssertEqual(try runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: URL(fileURLWithPath: placed.path)), "feat/new-thing")
    }

    func testRealGitStartsANewBranchAtTheBase() throws {
        let (repo, head) = try makeRepo()
        try "b\n".write(to: repo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "second"], in: repo)

        let placed = try GitWorktrees().provide(branch: "feat/from-base", base: head, in: repo.path)

        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: URL(fileURLWithPath: placed.path)), head)
    }

    func testRealGitChecksOutAnExistingBranchAndFindsItAgain() throws {
        let (repo, _) = try makeRepo()
        try runGit(["branch", "feat/existing"], in: repo)

        let first = try GitWorktrees().provide(branch: "feat/existing", base: nil, in: repo.path)
        let again = try GitWorktrees().provide(branch: "feat/existing", base: nil, in: repo.path)

        XCTAssertTrue(first.created)
        XCTAssertFalse(again.created)
        XCTAssertEqual(again.path, first.path)
    }

    func testRealGitFindsAWorktreeKeptSomewhereElse() throws {
        let (repo, _) = try makeRepo()
        let custom = tempDir.appendingPathComponent("custom-dir")
        try runGit(["worktree", "add", "-q", "-b", "feat/kept", custom.path, "HEAD"], in: repo)

        let placed = try GitWorktrees().provide(branch: "feat/kept", base: nil, in: repo.path)

        XCTAssertEqual(placed, ProvidedWorktree(path: ProjectPath.canonical(custom.path), created: false))
    }

    func testRealGitRefusesTheBranchTheRootHasCheckedOut() throws {
        let (repo, _) = try makeRepo()

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "main", base: nil, in: repo.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInProjectRoot(branch: "main", root: ProjectPath.canonical(repo.path)))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".worktrees").path))
    }

    func testRealGitRefusesAPathSomethingElseHolds() throws {
        let (repo, _) = try makeRepo()
        let taken = repo.appendingPathComponent(".worktrees/feat-taken")
        try FileManager.default.createDirectory(at: taken, withIntermediateDirectories: true)

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "feat/taken", base: nil, in: repo.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .pathTaken(path: ProjectPath.canonical(taken.path), branch: "feat/taken"))
        }
        let branches = try runGit(["branch", "--list", "feat/taken"], in: repo)
        XCTAssertEqual(branches, "", "a refused request leaves no branch behind")
    }

    func testRealGitRefusesABaseItDoesNotKnowWithGitsOwnWords() throws {
        let (repo, _) = try makeRepo()

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "feat/bad-base", base: "nonexistent-ref-xyz", in: repo.path)) {
            XCTAssertTrue($0.localizedDescription.contains("nonexistent-ref-xyz"), $0.localizedDescription)
        }
        XCTAssertEqual(try runGit(["branch", "--list", "feat/bad-base"], in: repo), "")
    }

    func testRealGitRefusesAFolderThatIsNoRepository() throws {
        let plain = tempDir.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "feat/x", base: nil, in: plain.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .notARepository(plain.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathComponent(".worktrees").path))
    }

    func testRealGitABareRepositoryFindsItsWorktreesButHasNowhereToMakeOne() throws {
        let (repo, _) = try makeRepo()
        let bare = tempDir.appendingPathComponent("bare.git")
        try runGit(["clone", "-q", "--bare", repo.path, bare.path], in: tempDir)
        let first = tempDir.appendingPathComponent("wt-first")
        let second = tempDir.appendingPathComponent("wt-second")
        try runGit(["worktree", "add", "-q", "-b", "feat/first", first.path, "main"], in: bare)
        try runGit(["worktree", "add", "-q", "-b", "feat/second", second.path, "main"], in: bare)

        let found = try GitWorktrees().provide(branch: "feat/second", base: nil, in: first.path)

        XCTAssertEqual(found, ProvidedWorktree(path: ProjectPath.canonical(second.path), created: false))
        XCTAssertThrowsError(try GitWorktrees().provide(branch: "feat/third", base: nil, in: first.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .bareRepository(ProjectPath.canonical(bare.path)))
        }
    }

    // MARK: - Real git: from inside a worktree

    func testRealGitAWorktreeRequestedFromInsideAWorktreeIsMadeBesideItNotInsideIt() throws {
        let (repo, _) = try makeRepo()
        let caller = try GitWorktrees().provide(branch: "feat/x", base: nil, in: repo.path)
        let callerFolder = URL(fileURLWithPath: caller.path)
        try "x\n".write(to: callerFolder.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: callerFolder)
        try runGit(["commit", "-q", "-m", "on x"], in: callerFolder)

        let placed = try GitWorktrees().provide(branch: "feat/y", base: nil, in: caller.path)

        XCTAssertEqual(placed.path, ProjectPath.canonical(repo.appendingPathComponent(".worktrees/feat-y").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: callerFolder.appendingPathComponent(".worktrees").path))
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: URL(fileURLWithPath: placed.path)),
                       try runGit(["rev-parse", "HEAD"], in: callerFolder), "a new branch still starts where the caller is")
    }

    func testRealGitTheMainCheckoutsBranchIsRefusedToACallerInAWorktree() throws {
        let (repo, _) = try makeRepo()
        let caller = try GitWorktrees().provide(branch: "feat/x", base: nil, in: repo.path)

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "main", base: nil, in: caller.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInMainWorktree(branch: "main", root: ProjectPath.canonical(repo.path)))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".worktrees/main").path))
    }

    func testRealGitTheCallersOwnBranchIsRefusedToACallerInAWorktree() throws {
        let (repo, _) = try makeRepo()
        let caller = try GitWorktrees().provide(branch: "feat/x", base: nil, in: repo.path)

        XCTAssertThrowsError(try GitWorktrees().provide(branch: "feat/x", base: nil, in: caller.path)) {
            XCTAssertEqual($0 as? WorktreeRefusal, .branchInProjectRoot(branch: "feat/x", root: caller.path))
        }
    }

    func testRealGitAnotherWorktreesBranchIsFoundByACallerInAWorktree() throws {
        let (repo, _) = try makeRepo()
        let caller = try GitWorktrees().provide(branch: "feat/x", base: nil, in: repo.path)
        let other = try GitWorktrees().provide(branch: "feat/other", base: nil, in: repo.path)

        let found = try GitWorktrees().provide(branch: "feat/other", base: nil, in: caller.path)

        XCTAssertEqual(found, ProvidedWorktree(path: other.path, created: false))
    }
}
