import XCTest
@testable import LinkCKit

/// A verification takes the repository's lock around everything it does, so it never runs beside a
/// worker's own full suite. It only tries for it: when another run holds it, nothing starts and nothing waits.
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
        /// When set, the lock is held by this run.
        var heldBy: RepositoryLock.Waiting?
        /// The folder and command each `acquire` was asked for.
        let asked: Asked

        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(folder: URL, command: String)] = []
            func add(_ folder: URL, _ command: String) { lock.withLock { items.append((folder, command)) } }
            var all: [(folder: URL, command: String)] { lock.withLock { items } }
        }

        func tryAcquire(repositoryOf folder: URL, command: String) async throws -> RepositoryLockAttempt {
            asked.add(folder, command)
            if let failure { throw failure }
            if let heldBy { return .held(heldBy) }
            events.add("acquire after \(git.workspaces.count) git calls")
            return .acquired(Hold(events: events, git: git))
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

    private func setup(
        heads: [String], command: Result<ProcessResult, Error>, lockFailure: Error? = nil, heldBy: RepositoryLock.Waiting? = nil
    ) -> Setup {
        let events = Events()
        let git = ScriptedGit(heads: heads)
        let asked = ScriptedLocking.Asked()
        let environments = LoggingRunner.Environments()
        let runner = VerificationRunner(
            git: git, runner: LoggingRunner(events: events, git: git, result: command, environments: environments), shell: "/bin/zsh",
            locking: ScriptedLocking(events: events, git: git, failure: lockFailure, heldBy: heldBy, asked: asked))
        return Setup(runner: runner, events: events, git: git, asked: asked, environments: environments)
    }

    /// The run's `onStart` calls, as events: "start after N git calls".
    private func startMarker(_ events: Events, _ git: ScriptedGit) -> @Sendable () -> Void {
        { events.add("start after \(git.workspaces.count) git calls") }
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

        let attempt = await s.runner.gate(verification, in: root, onStart: startMarker(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("the lock was free: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all[1]), 0, "the run says it started before its first check")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count, "kept until the last check after the command")
        XCTAssertGreaterThan(s.git.workspaces.count, 0)
    }

    func testAVerifyHoldsTheLockFromBeforeItsFirstCheckToAfterTheCommand() async {
        let s = setup(heads: [head], command: exits(0))

        let attempt = await s.runner.verify(verification, sha: head, in: root, onStart: startMarker(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("the lock was free: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count)
    }

    func testTheLockIsForTheRepositoryOfTheRootAndNamesTheCommand() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gateVerdict(verification, in: root)

        XCTAssertEqual(s.asked.all.map(\.folder), [root])
        XCTAssertEqual(s.asked.all.map(\.command), ["run-tests"])
    }

    /// A check that fails before the command runs still gives the lock back.
    func testTheLockIsGivenBackWhenACheckStopsTheRun() async {
        let s = setup(heads: [head], command: exits(1))

        let verdict = await s.runner.gateVerdict(verification, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(steps(s.events.all), ["acquire", "release"], "the command never ran, and the lock was released")
    }

    func testTheLockIsGivenBackWhenTheCommandTimesOut() async {
        let s = setup(heads: [head], command: .failure(ProcessRunnerError.timedOut(seconds: 5)))

        let verdict = await s.runner.verifyVerdict(verification, sha: head, in: root)

        XCTAssertEqual(verdict.reason, "timed out after 5s")
        XCTAssertEqual(steps(s.events.all), ["acquire", "run", "release"])
    }

    // MARK: A lock another run holds

    /// Waiting would keep the run in its workspace's slot for as long as the holder runs, and the workspace
    /// with it. So it says who holds the lock and does nothing else.
    func testAGateThatFindsTheLockHeldStartsNothingAndNamesTheHolder() async {
        let holder = RepositoryLock.Holder(pid: 4242, command: "swift test")
        let s = setup(heads: [base], command: exits(1), heldBy: .holder(holder))

        let attempt = await s.runner.gate(verification, in: root, onStart: startMarker(s.events, s.git))

        XCTAssertEqual(attempt, .repositoryHeld(holder: "4242 (swift test)"))
        XCTAssertEqual(s.events.all, [], "nothing started, not even the start notice")
        XCTAssertEqual(s.git.workspaces.count, 0, "and git was not asked anything")
    }

    func testAVerifyThatFindsTheLockHeldStartsNothingAndNamesTheHolder() async {
        let s = setup(heads: [head], command: exits(0), heldBy: .holder(RepositoryLock.Holder(pid: 7, command: "linkc exclusive swift test")))

        let attempt = await s.runner.verify(verification, sha: head, in: root, onStart: startMarker(s.events, s.git))

        XCTAssertEqual(attempt, .repositoryHeld(holder: "7 (linkc exclusive swift test)"))
        XCTAssertEqual(s.events.all, [])
    }

    func testAHolderTheFileDoesNotNameIsAnotherRun() async {
        let s = setup(heads: [base], command: exits(1), heldBy: .unrecorded)

        let attempt = await s.runner.gate(verification, in: root, onStart: {})

        XCTAssertEqual(attempt, .repositoryHeld(holder: "another run"))
    }

    func testAGateThatCannotTakeTheLockRunsNothingAndSaysWhy() async {
        let s = setup(heads: [base], command: exits(1), lockFailure: LinkCError.process("the lock file cannot be opened"))

        let attempt = await s.runner.gate(verification, in: root, onStart: startMarker(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("a failure is a verdict, not a held lock: \(attempt)") }
        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "gate failed: could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(s.events.all, [], "nothing ran")
        XCTAssertEqual(s.git.workspaces.count, 0, "and git was not asked anything")
    }

    func testAVerifyThatCannotTakeTheLockRunsNothingAndSaysWhy() async {
        let s = setup(heads: [head], command: exits(0), lockFailure: LinkCError.process("the lock file cannot be opened"))

        let verdict = await s.runner.verifyVerdict(verification, sha: head, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(s.events.all, [])
    }

    /// A command that goes through `linkc exclusive` itself is part of this run, not a second one: it gets
    /// what the hold gives, the token that names this hold.
    func testTheCommandIsGivenWhatTheHoldGives() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gateVerdict(verification, in: root)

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

    func testAWorktreeAndItsMainCheckoutShareOneLockWhoseFileNamesTheVerification() async throws {
        try git(["init", "-q"])
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"])
        let worktree = folder.appendingPathComponent("wt")
        try git(["worktree", "add", "-q", worktree.path])
        let locking = LiveRepositoryLocking(directory: locks)
        let repo = folder.appendingPathComponent("repo")

        guard case .acquired(let first) = try await locking.tryAcquire(repositoryOf: repo, command: "swift test") else {
            return XCTFail("nothing held the lock")
        }
        let root = ProjectPath.canonical(repo.path)
        let file = RepositoryLock.lockFile(for: root, in: locks)
        let token = try XCTUnwrap(first.environment[RepositoryLock.tokenVariable(forRoot: root)], "the hold's token is named for the root")
        XCTAssertEqual(first.environment.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "\(getpid())\n\(token)\nlinkC verification: swift test\n")

        let fromTheWorktree = try await locking.tryAcquire(repositoryOf: worktree, command: "swift test")
        guard case .held(let waiting) = fromTheWorktree else { return XCTFail("the worktree's try took the main checkout's lock") }
        XCTAssertEqual(waiting, .holder(RepositoryLock.Holder(pid: getpid(), command: "linkC verification: swift test")))

        first.release()
        guard case .acquired(let second) = try await locking.tryAcquire(repositoryOf: worktree, command: "swift test") else {
            return XCTFail("the lock was released")
        }
        second.release()
    }

    /// linkC itself may have been started from a command that holds the repository. The verification does
    /// not read its own process's environment, so it never passes for part of that run.
    func testAVerificationIsNeverInsideAnotherRunEvenIfLinkCWasStartedInsideOne() async throws {
        try git(["init", "-q"])
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"])
        let repo = folder.appendingPathComponent("repo")
        let root = ProjectPath.canonical(repo.path)
        guard case .acquired(let outer) = try RepositoryLock.tryAcquire(root: root, command: "outer", in: locks, environment: [:]) else {
            return XCTFail("nothing held the lock")
        }
        defer { outer.release() }
        let variable = RepositoryLock.tokenVariable(forRoot: root)
        setenv(variable, try XCTUnwrap(outer.environment[variable]), 1)
        defer { unsetenv(variable) }

        let attempt = try await LiveRepositoryLocking(directory: locks).tryAcquire(repositoryOf: repo, command: "swift test")

        guard case .held = attempt else { return XCTFail("a verification passed for part of the outer run") }
    }
}
