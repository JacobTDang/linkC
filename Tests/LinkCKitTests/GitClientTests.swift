import XCTest
@testable import LinkCKit

/// Real git against a temporary repository — which exit status means what is the contract.
final class GitClientTests: XCTestCase {
    private var repo: URL!
    private let git = GitClient()

    override func setUpWithError() throws {
        try super.setUpWithError()
        repo = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try write("a\n", "Tests/Sub/X.swift")
        try write("build/\n", ".gitignore")
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "base"], in: repo)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: repo)
        try super.tearDownWithError()
    }

    private func write(_ text: String, _ path: String) throws {
        let url = repo.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commitNewFile() throws -> String {
        try write("c\n", "new.txt")
        try runGit(["add", "new.txt"], in: repo)
        try runGit(["commit", "-q", "-m", "next"], in: repo)
        return try git.headSha(in: repo)
    }

    func testHeadAndResolveCommit() throws {
        let head = try git.headSha(in: repo)
        XCTAssertEqual(head.count, 40)
        XCTAssertEqual(try git.resolveCommit(String(head.prefix(7)), in: repo), head)
        XCTAssertEqual(try git.resolveCommit("main", in: repo), head)
        XCTAssertThrowsError(try git.resolveCommit("deadbeef", in: repo)) {
            XCTAssertTrue($0.localizedDescription.contains("'deadbeef' is not a commit"), $0.localizedDescription)
        }
    }

    func testStatusIgnoresLinkcAndIgnoredFilesAndUntrackedButNotEdited() throws {
        XCTAssertTrue(try git.isClean(in: repo))
        try write("x", ".linkc/inbox.json")
        try write("y", "build/out")
        XCTAssertTrue(try git.isClean(in: repo), "linkC's own state and ignored files are not changes")
        // D18a: only TRACKED changes make the tree unclean — an untracked, un-ignored file is
        // surfaced separately (untrackedFiles), never a failure on its own.
        try write("z", "untracked.txt")
        XCTAssertTrue(try git.isClean(in: repo), "an untracked file does not fail the clean-tree check")
        XCTAssertEqual(try git.untrackedFiles(in: repo), ["untracked.txt"])
        try FileManager.default.removeItem(at: repo.appendingPathComponent("untracked.txt"))
        try write("edited\n", "Tests/Sub/X.swift")
        XCTAssertFalse(try git.isClean(in: repo), "a tracked edit still makes the tree unclean")
        XCTAssertEqual(try git.modifiedFiles(in: repo), ["Tests/Sub/X.swift"])
    }

    /// Git prints a name with non-ASCII characters as an escaped, quoted string unless told not to; the paths it
    /// names are looked up on disk, so they must come back as they are spelled.
    func testStatusNamesANonAsciiFileAsItIsSpelled() throws {
        try "x".write(to: repo.appendingPathComponent("café-naïve.swift"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try git.modifiedFiles(in: repo), ["café-naïve.swift"])
    }

    /// A new folder is one `?? folder/` line unless asked otherwise; asked, git lists each file in it and leaves out
    /// the ones the repository ignores, which a caller walking the folder itself could not tell.
    func testStatusCanListEachUntrackedFileInsteadOfItsFolderAndLeavesOutTheIgnoredOnes() throws {
        try write("a", "Feature/a.swift")
        try write("b", "Feature/b.swift")
        try write("c", "Feature/build/x.swift")
        XCTAssertEqual(try git.statusPorcelain(in: repo), "?? Feature/")
        let listed = try git.statusPorcelainListingUntrackedFiles(in: repo, excludingFolders: []).split(separator: "\n").map(String.init).sorted()
        XCTAssertEqual(listed, ["?? Feature/a.swift", "?? Feature/b.swift"])
    }

    /// A folder git does not ignore, `node_modules` in a project with no `.gitignore`, can hold a hundred thousand files
    /// that Graphify never reads: they are left out of the list, wherever the folder is.
    func testListingUntrackedFilesLeavesOutTheFoldersItIsToldTo() throws {
        try write("a", "Feature/a.swift")
        try write("b", "node_modules/pkg/index.js")
        try write("c", "Sources/web/node_modules/pkg/index.js")
        try write("d", ".omc/state.json")
        try write("e", "Sources/build.swift")
        let listed = try git.statusPorcelainListingUntrackedFiles(in: repo, excludingFolders: ["node_modules", ".omc"])
            .split(separator: "\n").map(String.init).sorted()
        XCTAssertEqual(listed, ["?? Feature/a.swift", "?? Sources/build.swift"])
    }

    /// linkC's own `.linkc` state is no change in the project, listed or not.
    func testListingUntrackedFilesLeavesOutLinkcsOwnFolder() throws {
        try write("x", ".linkc/inbox.json")
        XCTAssertEqual(try git.statusPorcelainListingUntrackedFiles(in: repo, excludingFolders: []), "")
    }

    /// `git status` refreshes the index and so takes `index.lock`, which would fail an agent's own commit that
    /// lands at the same moment: status asks for no optional locks.
    func testStatusTakesNoOptionalLocks() throws {
        let log = repo.appendingPathComponent("git-args.txt")
        let script = repo.appendingPathComponent("recording-git.sh")
        try "#!/bin/sh\necho \"$@\" > '\(log.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        _ = try GitClient(gitPath: script.path).statusPorcelain(in: repo)
        let arguments = try String(contentsOf: log, encoding: .utf8).split(separator: " ").map(String.init)
        XCTAssertEqual(arguments.first, "--no-optional-locks")
        XCTAssertTrue(arguments.contains("status"), "\(arguments)")
    }

    func testIsAncestor() throws {
        let base = try git.headSha(in: repo)
        let next = try commitNewFile()
        XCTAssertTrue(try git.isAncestor(base, of: next, in: repo))
        XCTAssertFalse(try git.isAncestor(next, of: base, in: repo))
        XCTAssertThrowsError(try git.isAncestor("deadbeefdeadbeef", of: next, in: repo))
    }

    func testChangedFilesAndFileExists() throws {
        let base = try git.headSha(in: repo)
        let next = try commitNewFile()
        XCTAssertEqual(try git.changedFiles(["Tests/Sub/X.swift"], from: base, to: next, in: repo), [])
        XCTAssertEqual(try git.changedFiles(["new.txt", "Tests/Sub/X.swift"], from: base, to: next, in: repo), ["new.txt"])
        XCTAssertTrue(try git.fileExists("Tests/Sub/X.swift", at: base, in: repo))
        XCTAssertFalse(try git.fileExists("Tests/Sub/Missing.swift", at: base, in: repo))
        XCTAssertFalse(try git.fileExists("new.txt", at: base, in: repo))
    }

    func testOutsideARepositoryThrows() throws {
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        XCTAssertThrowsError(try git.statusPorcelain(in: plain))
    }

    func testIsRepository() throws {
        XCTAssertTrue(GitClient.isRepository(repo))
        XCTAssertTrue(GitClient.isRepository(repo.appendingPathComponent("Tests/Sub")))
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        XCTAssertFalse(GitClient.isRepository(plain))
    }

    func testMissingGitFailsLoud() {
        XCTAssertThrowsError(try GitClient(gitPath: nil).headSha(in: repo)) {
            XCTAssertTrue($0.localizedDescription.contains("git not found"), $0.localizedDescription)
        }
    }

    /// D17: a raw `ProcessRunnerError.timedOut` has no `LocalizedError` conformance — it must
    /// never escape `GitClient` as-is, or it renders as an opaque "error 0." in verdicts and MCP
    /// output. `GitClient` wraps it into a descriptive `LinkCError.process`.
    func testGitTimeoutBecomesADescriptiveError() throws {
        let script = repo.appendingPathComponent("slow-git.sh")
        try "#!/bin/sh\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let slowGit = GitClient(timeout: 1.2, gitPath: script.path)
        XCTAssertThrowsError(try slowGit.headSha(in: repo)) { error in
            XCTAssertEqual(error.localizedDescription, "git rev-parse timed out after 1s")
        }
    }

    /// A temporary linked worktree of `repo` on a new branch, removed with the test.
    private func addWorktree(_ name: String, branch: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        let root: URL = repo
        addTeardownBlock {
            _ = try? runGit(["worktree", "remove", "--force", dir.path], in: root)
            try? FileManager.default.removeItem(at: dir)
        }
        if let branch {
            _ = try runGit(["worktree", "add", dir.path, "-b", branch], in: repo)
        } else {
            _ = try runGit(["worktree", "add", "--detach", dir.path], in: repo)
        }
        return dir
    }

    func testTheWorktreeHoldingABranchIsFound() throws {
        let dir = try addWorktree("linkc-wt", branch: "feature/worktree-branch")
        let found = try XCTUnwrap(try git.worktree(holding: "feature/worktree-branch", in: repo))
        XCTAssertEqual(ProjectPath.canonical(found.path), ProjectPath.canonical(dir.path))
    }

    func testTheRootHoldsItsOwnBranch() throws {
        let found = try XCTUnwrap(try git.worktree(holding: "main", in: repo))
        XCTAssertEqual(ProjectPath.canonical(found.path), ProjectPath.canonical(repo.path))
    }

    func testABranchNoWorktreeHoldsHasNone() throws {
        _ = try runGit(["branch", "unlinked-branch"], in: repo)
        XCTAssertNil(try git.worktree(holding: "unlinked-branch", in: repo))
        XCTAssertNil(try git.worktree(holding: "does-not-exist", in: repo))
    }

    /// Only the exact branch matches: a sibling sharing its prefix, and a detached worktree, don't.
    func testOnlyTheExactBranchMatches() throws {
        let sibling = try addWorktree("linkc-wt-sibling", branch: "feature/x-2")
        _ = try addWorktree("linkc-wt-detached", branch: nil)
        XCTAssertNil(try git.worktree(holding: "feature/x", in: repo))
        let found = try XCTUnwrap(try git.worktree(holding: "feature/x-2", in: repo))
        XCTAssertEqual(ProjectPath.canonical(found.path), ProjectPath.canonical(sibling.path))
    }

    func testAWorktreePathWithASpaceAndAFullRefName() throws {
        let dir = try addWorktree("linkc wt spaced", branch: "task/spaced")
        let byName = try XCTUnwrap(try git.worktree(holding: "task/spaced", in: repo))
        XCTAssertEqual(ProjectPath.canonical(byName.path), ProjectPath.canonical(dir.path))
        let byRef = try XCTUnwrap(try git.worktree(holding: "refs/heads/task/spaced", in: repo))
        XCTAssertEqual(ProjectPath.canonical(byRef.path), ProjectPath.canonical(dir.path))
    }

    /// A worktree whose folder is gone is not a checkout to run in: the lookup says so.
    func testAWorktreeWhoseFolderIsGoneIsReported() throws {
        let dir = try addWorktree("linkc-wt-gone", branch: "task/gone")
        try FileManager.default.removeItem(at: dir)
        XCTAssertThrowsError(try git.worktree(holding: "task/gone", in: repo)) { error in
            XCTAssertTrue(error.localizedDescription.contains("git worktree prune"), error.localizedDescription)
        }
    }
    /// Commits made since a moment, newest first, read by their commit time: what a worker did since its task
    /// started. At most `limit` come back, with the count of all of them and the branch they are on.
    func testRecentCommitsListTheNewestUpToTheLimitAndCountThemAll() throws {
        try commitDated(4_000_000_000, "before the task")
        let first = try commitDated(4_000_000_100, "feat: first")
        let second = try commitDated(4_000_000_200, "fix: second; with a semicolon")
        let third = try commitDated(4_000_000_300, "fix: third")
        let since = Date(timeIntervalSince1970: 4_000_000_050)

        XCTAssertEqual(try git.recentCommits(since: since, limit: 2, in: repo), CommitLog(branch: "main", commits: [
            GitCommit(sha: third, subject: "fix: third"),
            GitCommit(sha: second, subject: "fix: second; with a semicolon"),
        ], total: 3))
        XCTAssertEqual(try git.recentCommits(since: since, limit: 5, in: repo).commits.map(\.sha), [third, second, first])
        XCTAssertEqual(try git.recentCommits(since: Date(timeIntervalSince1970: 4_000_000_400), limit: 5, in: repo),
                       CommitLog(branch: "main", commits: [], total: 0))
    }

    /// With `log.showSignature` set, git prints a signed commit's check result ("No signature", ...) among the
    /// commits; linkC's read turns it off.
    func testRecentCommitsIgnoreALogShowSignatureSetting() throws {
        let key = repo.appendingPathComponent("signing-key")
        let keygen = try LiveProcessRunner.runCapturingSync(
            executable: "/usr/bin/ssh-keygen", args: ["-q", "-t", "ed25519", "-N", "", "-f", key.path], cwd: repo, timeout: 10)
        XCTAssertEqual(keygen.status, 0, keygen.stderr)
        try runGit(["-c", "gpg.format=ssh", "-c", "user.signingkey=\(key.path)",
                    "commit", "-q", "--allow-empty", "-S", "-m", "signed"], in: repo)
        let sha = try git.headSha(in: repo)
        try runGit(["config", "log.showSignature", "true"], in: repo)

        // Not 1970: git reads `@<seconds>` below 100,000,000 as the current time.
        XCTAssertEqual(try git.recentCommits(since: Date(timeIntervalSince1970: 1_000_000_000), limit: 1, in: repo).commits,
                       [GitCommit(sha: sha, subject: "signed")])
    }

    func testRecentCommitsOnADetachedHeadHaveNoBranch() throws {
        try commitDated(4_000_000_100, "one")
        try runGit(["checkout", "-q", "--detach"], in: repo)
        XCTAssertNil(try git.recentCommits(since: Date(timeIntervalSince1970: 4_000_000_000), limit: 5, in: repo).branch)
    }

    func testRecentCommitsOutsideARepositoryThrowGitsOwnError() throws {
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-nogit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        XCTAssertThrowsError(try git.recentCommits(since: Date(), limit: 5, in: plain)) { error in
            XCTAssertTrue(error.localizedDescription.contains("not a git repository"), error.localizedDescription)
        }
    }

    /// An empty commit whose author and committer time is `seconds` since 1970. Returns its full sha.
    @discardableResult
    private func commitDated(_ seconds: Int, _ subject: String) throws -> String {
        let date = "@\(seconds) +0000"
        var env = ProcessInfo.processInfo.environment
        env["GIT_COMMITTER_DATE"] = date
        env["GIT_AUTHOR_DATE"] = date
        let result = try LiveProcessRunner.runCapturingSync(
            executable: try XCTUnwrap(GitClient.resolveGit()),
            args: ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", subject],
            cwd: repo, env: env, timeout: 10)
        XCTAssertEqual(result.status, 0, result.stderr)
        return try git.headSha(in: repo)
    }
}
