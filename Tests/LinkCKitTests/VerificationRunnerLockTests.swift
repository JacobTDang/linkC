import XCTest
@testable import LinkCKit

/// A verification takes the repository's lock around everything it does, so it never runs beside a
/// worker's own full suite.
final class VerificationRunnerLockTests: XCTestCase {
    private let base = String(repeating: "b", count: 40)
    private let head = String(repeating: "c", count: 40)
    private let root = URL(fileURLWithPath: "/tmp/linkc-lock-root")
    private let verification = Verification(branch: "task/x", baseSha: String(repeating: "b", count: 40), command: "run-tests",
                                             testPaths: ["T.swift"], timeoutSeconds: 5)

    /// What happened, in order, with how many git calls had been made by then.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    /// What a hold gives the command it runs: the token of the repository, as a real hold would.
    private static let holdEnvironment = ["LINKC_EXCLUSIVE_HOLD_TEST": "token-1"]

    private struct Hold: RepositoryHold {
        let events: Events
        let git: ScriptedGit
        var environment: [String: String] { VerificationRunnerLockTests.holdEnvironment }
        func release() { events.add("release after \(git.workspaces.count) git calls") }
    }

    private struct ScriptedLocking: RepositoryLocking {
        let events: Events
        let git: ScriptedGit
        var failure: Error?
        /// The folder and command each `acquire` was asked for.
        let asked: Asked

        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(folder: URL, command: String)] = []
            func add(_ folder: URL, _ command: String) { lock.withLock { items.append((folder, command)) } }
            var all: [(folder: URL, command: String)] { lock.withLock { items } }
        }

        func acquire(repositoryOf folder: URL, command: String) async throws -> any RepositoryHold {
            asked.add(folder, command)
            if let failure { throw failure }
            events.add("acquire after \(git.workspaces.count) git calls")
            return Hold(events: events, git: git)
        }
    }

    /// Answers like a command and writes into the event log when it is run.
    private struct LoggingRunner: ProcessRunner {
        let events: Events
        let git: ScriptedGit
        var result: Result<ProcessResult, Error>
        let environments: Environments

        final class Environments: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [[String: String]] = []
            func add(_ environment: [String: String]) { lock.withLock { items.append(environment) } }
            var all: [[String: String]] { lock.withLock { items } }
        }

        func runCapturing(_ executable: String, args: [String], cwd: URL?, timeout: TimeInterval) async throws -> ProcessResult {
            try await runCapturing(executable, args: args, cwd: cwd, env: [:], timeout: timeout)
        }

        func runCapturing(_ executable: String, args: [String], cwd: URL?, env: [String: String], timeout: TimeInterval) async throws -> ProcessResult {
            events.add("run after \(git.workspaces.count) git calls")
            environments.add(env)
            return try result.get()
        }
    }

    private struct Setup {
        let runner: VerificationRunner
        let events: Events
        let git: ScriptedGit
        let asked: ScriptedLocking.Asked
        let environments: LoggingRunner.Environments
    }

    private func setup(heads: [String], command: Result<ProcessResult, Error>, lockFailure: Error? = nil) -> Setup {
        let events = Events()
        let git = ScriptedGit(heads: heads)
        let asked = ScriptedLocking.Asked()
        let environments = LoggingRunner.Environments()
        let runner = VerificationRunner(
            git: git, runner: LoggingRunner(events: events, git: git, result: command, environments: environments), shell: "/bin/zsh",
            locking: ScriptedLocking(events: events, git: git, failure: lockFailure, asked: asked))
        return Setup(runner: runner, events: events, git: git, asked: asked, environments: environments)
    }

    private func exits(_ status: Int32) -> Result<ProcessResult, Error> {
        .success(ProcessResult(status: status, stdout: "", stderr: ""))
    }

    /// The step each event is, without its git-call count.
    private func steps(_ events: [String]) -> [String] {
        events.map { String($0.split(separator: " ").first ?? "") }
    }

    private func gitCalls(in event: String?) -> Int? {
        event.flatMap { $0.split(separator: " ").dropFirst(2).first }.flatMap { Int($0) }
    }

    func testAGateHoldsTheLockFromBeforeItsFirstCheckToAfterTheCommand() async {
        let s = setup(heads: [base], command: exits(1))

        let verdict = await s.runner.gate(verification, in: root)

        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count, "kept until the last check after the command")
        XCTAssertGreaterThan(s.git.workspaces.count, 0)
    }

    func testAVerifyHoldsTheLockFromBeforeItsFirstCheckToAfterTheCommand() async {
        let s = setup(heads: [head], command: exits(0))

        let verdict = await s.runner.verify(verification, sha: head, in: root)

        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count)
    }

    func testTheLockIsForTheRepositoryOfTheRootAndNamesTheCommand() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gate(verification, in: root)

        XCTAssertEqual(s.asked.all.map(\.folder), [root])
        XCTAssertEqual(s.asked.all.map(\.command), ["run-tests"])
    }

    /// A check that fails before the command runs still gives the lock back.
    func testTheLockIsGivenBackWhenACheckStopsTheRun() async {
        let s = setup(heads: [head], command: exits(1))

        let verdict = await s.runner.gate(verification, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(steps(s.events.all), ["acquire", "release"], "the command never ran, and the lock was released")
    }

    func testTheLockIsGivenBackWhenTheCommandTimesOut() async {
        let s = setup(heads: [head], command: .failure(ProcessRunnerError.timedOut(seconds: 5)))

        let verdict = await s.runner.verify(verification, sha: head, in: root)

        XCTAssertEqual(verdict.reason, "timed out after 5s")
        XCTAssertEqual(steps(s.events.all), ["acquire", "run", "release"])
    }

    func testAGateThatCannotTakeTheLockRunsNothingAndSaysWhy() async {
        let s = setup(heads: [base], command: exits(1), lockFailure: LinkCError.process("the lock file cannot be opened"))

        let verdict = await s.runner.gate(verification, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "gate failed: could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(s.events.all, [], "nothing ran")
        XCTAssertEqual(s.git.workspaces.count, 0, "and git was not asked anything")
    }

    func testAVerifyThatCannotTakeTheLockRunsNothingAndSaysWhy() async {
        let s = setup(heads: [head], command: exits(0), lockFailure: LinkCError.process("the lock file cannot be opened"))

        let verdict = await s.runner.verify(verification, sha: head, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(s.events.all, [])
    }

    func testAWaitThatIsCancelledSaysSo() async {
        let s = setup(heads: [head], command: exits(0), lockFailure: CancellationError())

        let verdict = await s.runner.verify(verification, sha: head, in: root)

        XCTAssertEqual(verdict.reason, "cancelled while waiting for the repository lock")
    }

    /// A command that goes through `linkc exclusive` itself is part of this run, not a second one: it gets
    /// what the hold gives, the token that names this hold.
    func testTheCommandIsGivenWhatTheHoldGives() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gate(verification, in: root)

        XCTAssertEqual(s.environments.all, [Self.holdEnvironment])
    }
}

/// The lock a verification takes is the one `linkc exclusive` takes, on the repository's root.
final class LiveRepositoryLockingTests: XCTestCase {
    private var folder: URL!
    private var locks: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-live-locking-\(UUID().uuidString)", isDirectory: true)
        locks = folder.appendingPathComponent("locks", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("repo"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func git(_ arguments: [String]) throws {
        let path = try XCTUnwrap(GitClient.resolveGit(), "git was not found")
        let result = try LiveProcessRunner.runCapturingSync(
            executable: path, args: ["-C", folder.appendingPathComponent("repo").path] + arguments, cwd: nil, timeout: 30)
        XCTAssertEqual(result.status, 0, "git \(arguments): \(result.stderr)")
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    func testAWorktreeAndItsMainCheckoutShareOneLockWhoseFileNamesTheVerification() async throws {
        try git(["init", "-q"])
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"])
        let worktree = folder.appendingPathComponent("wt")
        try git(["worktree", "add", "-q", worktree.path])
        let locking = LiveRepositoryLocking(directory: locks)
        let repo = folder.appendingPathComponent("repo")

        let first = try await locking.acquire(repositoryOf: repo, command: "swift test")
        let root = ProjectPath.canonical(repo.path)
        let file = RepositoryLock.lockFile(for: root, in: locks)
        let token = try XCTUnwrap(first.environment[RepositoryLock.tokenVariable(forRoot: root)], "the hold's token is named for the root")
        XCTAssertEqual(first.environment.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "\(getpid())\n\(token)\nlinkC verification: swift test\n")

        let got = Flag()
        let second = Task {
            let hold = try await locking.acquire(repositoryOf: worktree, command: "swift test")
            got.set()
            return hold
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(got.isSet, "the worktree's verification waits for the main checkout's")

        first.release()
        let hold = try await second.value
        XCTAssertTrue(got.isSet)
        hold.release()
    }
}
