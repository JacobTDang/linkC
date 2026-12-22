import XCTest
@testable import LinkCKit

/// A verification takes the repository's lock around everything it does, so it never runs beside a
/// worker's own full suite. When another run holds it, the verification waits for it off the caller's
/// actor, looking as often as `linkc exclusive` does, and starts only once it has the lock and the caller
/// says it may.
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

    /// What one try at the lock finds.
    private enum Step {
        case free
        case held(RepositoryLock.Waiting)
        case fail(Error)
    }

    /// The tries' outcomes in order; once they run out, `then` repeats.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Step]
        private let then: Step
        init(_ steps: [Step], then: Step = .free) {
            self.steps = steps
            self.then = then
        }
        func next() -> Step { lock.withLock { steps.isEmpty ? then : steps.removeFirst() } }
    }

    private struct ScriptedLocking: RepositoryLocking {
        let events: Events
        let git: ScriptedGit
        let script: Script
        var repositoryFailure: Error?
        let asked: Asked

        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var folderItems: [URL] = []
            private var tryItems: [(repository: String, command: String)] = []
            func add(folder: URL) { lock.withLock { folderItems.append(folder) } }
            func add(repository: String, command: String) { lock.withLock { tryItems.append((repository, command)) } }
            var folders: [URL] { lock.withLock { folderItems } }
            var tries: [(repository: String, command: String)] { lock.withLock { tryItems } }
        }

        func repository(of folder: URL) async throws -> String {
            asked.add(folder: folder)
            if let repositoryFailure { throw repositoryFailure }
            return "repository-of-\(folder.lastPathComponent)"
        }

        func tryAcquire(repository: String, command: String) throws -> RepositoryLockAttempt {
            asked.add(repository: repository, command: command)
            switch script.next() {
            case .fail(let error): throw error
            case .held(let waiting): return .held(waiting)
            case .free:
                events.add("acquire after \(git.workspaces.count) git calls")
                return .acquired(Hold(events: events, git: git))
            }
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
        heads: [String], command: Result<ProcessResult, Error>, script: Script = Script([]), repositoryFailure: Error? = nil,
        pollInterval: Duration = .milliseconds(5), unrecordedAfter: Duration = .seconds(60)
    ) -> Setup {
        let events = Events()
        let git = ScriptedGit(heads: heads)
        let asked = ScriptedLocking.Asked()
        let environments = LoggingRunner.Environments()
        let runner = VerificationRunner(
            git: git, runner: LoggingRunner(events: events, git: git, result: command, environments: environments), shell: "/bin/zsh",
            locking: ScriptedLocking(events: events, git: git, script: script, repositoryFailure: repositoryFailure, asked: asked),
            pollInterval: pollInterval, unrecordedAfter: unrecordedAfter)
        return Setup(runner: runner, events: events, git: git, asked: asked, environments: environments)
    }

    /// Writes what the caller hears into the event log: who holds the repository, and the question whether
    /// the run may start, answered by `mayStart`.
    private func progress(
        _ events: Events, _ git: ScriptedGit, mayStart: @escaping @Sendable () -> VerificationStart = { .start }
    ) -> VerificationProgress {
        VerificationProgress(
            repositoryHeld: { events.add("held by \($0 ?? "nobody yet")") },
            mayStart: {
                events.add("start after \(git.workspaces.count) git calls")
                return mayStart()
            })
    }

    private func exits(_ status: Int32) -> Result<ProcessResult, Error> {
        .success(ProcessResult(status: status, stdout: "", stderr: ""))
    }

    private func holder(_ pid: Int32, _ command: String) -> Step {
        .held(.holder(RepositoryLock.Holder(pid: pid, command: command)))
    }

    /// The step each event is, without its details.
    private func steps(_ events: [String]) -> [String] {
        events.map { String($0.split(separator: " ").first ?? "") }
    }

    private func gitCalls(in event: String?) -> Int? {
        event.flatMap { $0.split(separator: " ").dropFirst(2).first }.flatMap { Int($0) }
    }

    func testAGateHoldsTheLockFromBeforeItsFirstCheckToAfterTheCommand() async {
        let s = setup(heads: [base], command: exits(1))

        let attempt = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("the lock was free: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all[1]), 0, "the run asks to start before its first check")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count, "kept until the last check after the command")
        XCTAssertGreaterThan(s.git.workspaces.count, 0)
    }

    func testAVerifyHoldsTheLockFromBeforeItsFirstCheckToAfterTheCommand() async {
        let s = setup(heads: [head], command: exits(0))

        let attempt = await s.runner.verify(verification, sha: head, in: root, progress: progress(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("the lock was free: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "run", "release"])
        XCTAssertEqual(gitCalls(in: s.events.all.first), 0, "taken before git is asked anything")
        XCTAssertEqual(gitCalls(in: s.events.all.last), s.git.workspaces.count)
    }

    func testTheLockIsForTheRepositoryOfTheRootAndNamesTheCommand() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gateVerdict(verification, in: root)

        XCTAssertEqual(s.asked.folders, [root])
        XCTAssertEqual(s.asked.tries.map(\.repository), ["repository-of-linkc-lock-root"])
        XCTAssertEqual(s.asked.tries.map(\.command), ["run-tests"])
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

    // MARK: Waiting for a lock another run holds

    func testAGateWaitsForAHeldLockAndRunsOnceItIsFree() async {
        let script = Script([holder(4242, "swift test"), holder(4242, "swift test"), holder(4242, "swift test")])
        let s = setup(heads: [base], command: exits(1), script: script)

        let attempt = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("it waited: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["held", "acquire", "start", "run", "release"])
        XCTAssertEqual(s.events.all.first, "held by 4242 (swift test)")
        XCTAssertEqual(s.asked.tries.count, 4, "three tries found it held, the fourth took it")
        XCTAssertEqual(s.asked.folders.count, 1, "the repository is worked out once, not at every try")
    }

    func testAVerifyWaitsForAHeldLockAndRunsOnceItIsFree() async {
        let s = setup(heads: [head], command: exits(0), script: Script([holder(7, "linkc exclusive swift test")]))

        let attempt = await s.runner.verify(verification, sha: head, in: root, progress: progress(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("it waited: \(attempt)") }
        XCTAssertTrue(verdict.passed, verdict.reason ?? "")
        XCTAssertEqual(steps(s.events.all), ["held", "acquire", "start", "run", "release"])
        XCTAssertEqual(s.events.all.first, "held by 7 (linkc exclusive swift test)")
    }

    /// The caller is told who holds the repository when that changes, not at every look.
    func testTheHolderIsAnnouncedOnceAndAgainWhenItChanges() async {
        let script = Script([holder(1, "a"), holder(1, "a"), holder(2, "b"), holder(2, "b"), holder(2, "b")])
        let s = setup(heads: [base], command: exits(1), script: script)

        _ = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        XCTAssertEqual(s.events.all.filter { $0.hasPrefix("held") }, ["held by 1 (a)", "held by 2 (b)"])
    }

    /// A holder the file does not name yet is most often one that has only just taken the lock and not
    /// written its record: it is not announced until it has stayed unnamed for a while.
    func testAnUnnamedHolderIsNotNamedUntilItHasStayedUnnamed() async {
        let script = Script([.held(.unrecorded), .held(.unrecorded), .held(.unrecorded)])
        let s = setup(heads: [base], command: exits(1), script: script, unrecordedAfter: .seconds(60))

        _ = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        XCTAssertEqual(s.events.all.filter { $0.hasPrefix("held") }, ["held by nobody yet"],
                       "told once that the lock is held, with no name: three looks over a few milliseconds are not long enough")
    }

    func testAnUnnamedHolderIsNamedOnceItHasStayedUnnamed() async {
        let script = Script(Array(repeating: .held(.unrecorded), count: 30))
        let s = setup(heads: [base], command: exits(1), script: script, pollInterval: .milliseconds(10), unrecordedAfter: .milliseconds(50))

        _ = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        XCTAssertEqual(s.events.all.filter { $0.hasPrefix("held") }, ["held by nobody yet", "held by another run"],
                       "told it is held at the first look, and named once it stayed unnamed")
    }

    /// The same cadence as `linkc exclusive`: a verification that looked less often would lose the lock to
    /// every waiter that looked more often, however long it waited.
    func testTheWaitLooksAsOftenAsLinkcExclusiveDoes() async throws {
        let s = setup(heads: [base], command: exits(1), script: Script([], then: holder(1, "a")), pollInterval: RepositoryLock.pollInterval)
        XCTAssertEqual(RepositoryLock.pollInterval, .milliseconds(100), "the command's own cadence")
        let (runner, verification, root, listening) = (s.runner, verification, root, progress(s.events, s.git))
        let waiting = Task { await runner.gate(verification, in: root, progress: listening) }

        try await Task.sleep(for: .milliseconds(650))
        waiting.cancel()
        _ = await waiting.value

        let looks = s.asked.tries.count
        XCTAssertGreaterThanOrEqual(looks, 4, "a look every 100 ms over 650 ms")
        XCTAssertLessThanOrEqual(looks, 8)
    }

    func testTheDefaultWaitLooksAsOftenAsLinkcExclusiveDoes() {
        XCTAssertEqual(VerificationRunner().pollInterval, RepositoryLock.pollInterval)
        XCTAssertEqual(VerificationRunner().unrecordedAfter, RepositoryLock.unrecordedAfter)
    }

    /// The caller cancels the wait of a task that ended or expired: nothing starts, nothing is held.
    func testACancelledWaitStopsWithoutStartingAnythingOrHoldingTheLock() async throws {
        let s = setup(heads: [base], command: exits(1), script: Script([], then: holder(9, "swift test")))
        let events = s.events
        let (runner, verification, root, listening) = (s.runner, verification, root, progress(s.events, s.git))
        let waiting = Task { await runner.gate(verification, in: root, progress: listening) }
        let announced = await eventually { events.all == ["held by 9 (swift test)"] }
        XCTAssertTrue(announced, "it is waiting: \(events.all)")

        waiting.cancel()
        let attempt = await waiting.value
        let triesAtStop = s.asked.tries.count
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(attempt, .stopped)
        XCTAssertEqual(events.all, ["held by 9 (swift test)"], "no acquire, no start, no run")
        XCTAssertEqual(s.asked.tries.count, triesAtStop, "it stopped looking")
        XCTAssertEqual(s.git.workspaces.count, 0)
    }

    /// The caller can say the run may not start now (no room for another run): the lock goes back at once, so
    /// nobody waits behind a run that is not going to start, and the run asks again after a look.
    func testARunTheCallerHasNoRoomForGivesTheLockBackAndAsksAgain() async {
        let s = setup(heads: [base], command: exits(1))
        let answers = Answers([.notNow, .notNow, .start])

        let attempt = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git, mayStart: { answers.next() }))

        guard case .finished = attempt else { return XCTFail("it started at last: \(attempt)") }
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "release", "acquire", "start", "release", "acquire", "start", "run", "release"])
    }

    /// The caller can say the run is not wanted any more (its task ended, the caller itself is gone): the lock
    /// goes back and the wait ends, instead of asking again for as long as it lives.
    func testARunTheCallerDoesNotWantAnyMoreEndsTheWaitAndGivesTheLockBack() async {
        let s = setup(heads: [base], command: exits(1))
        let (runner, verification, root) = (s.runner, verification, root)
        let told = progress(s.events, s.git, mayStart: { .stop })

        // Bounded: a wait that ignores the answer asks again for as long as it lives.
        let attempt: VerificationAttempt? = await withTaskGroup(of: VerificationAttempt?.self) { group in
            group.addTask { await runner.gate(verification, in: root, progress: told) }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        XCTAssertEqual(attempt, .stopped, "the wait ended on its own")
        XCTAssertEqual(steps(s.events.all), ["acquire", "start", "release"], "asked once, gave the lock back, ran nothing")
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [VerificationStart]
        init(_ items: [VerificationStart]) { self.items = items }
        func next() -> VerificationStart { lock.withLock { items.isEmpty ? .start : items.removeFirst() } }
    }

    func testALockErrorWhileWaitingEndsTheWaitWithAVerdict() async {
        let script = Script([holder(1, "a"), .fail(LinkCError.process("the lock file cannot be opened"))])
        let s = setup(heads: [base], command: exits(1), script: script)

        let attempt = await s.runner.gate(verification, in: root, progress: progress(s.events, s.git))

        guard case .finished(let verdict) = attempt else { return XCTFail("a failure is a verdict: \(attempt)") }
        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "gate failed: could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(steps(s.events.all), ["held"], "nothing ran")
    }

    func testAVerifyThatCannotTakeTheLockRunsNothingAndSaysWhy() async {
        let s = setup(heads: [head], command: exits(0), script: Script([.fail(LinkCError.process("the lock file cannot be opened"))]))

        let verdict = await s.runner.verifyVerdict(verification, sha: head, in: root)

        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.reason, "could not take the repository lock: the lock file cannot be opened")
        XCTAssertEqual(s.events.all, [])
    }

    func testARepositoryThatCannotBeFoundEndsTheGateWithAVerdictAndTakesNoLock() async {
        let s = setup(heads: [base], command: exits(1), repositoryFailure: LinkCError.process("not a git repository"))

        let verdict = await s.runner.gateVerdict(verification, in: root)

        XCTAssertEqual(verdict.reason, "gate failed: could not take the repository lock: not a git repository")
        XCTAssertEqual(s.asked.tries.count, 0)
        XCTAssertEqual(s.events.all, [])
    }

    /// A command that goes through `linkc exclusive` itself is part of this run, not a second one: it gets
    /// what the hold gives, the token that names this hold.
    func testTheCommandIsGivenWhatTheHoldGives() async {
        let s = setup(heads: [base], command: exits(1))

        _ = await s.runner.gateVerdict(verification, in: root)

        XCTAssertEqual(s.environments.all, [Self.holdEnvironment])
    }

    private func eventually(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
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

        let root = try await locking.repository(of: repo)
        XCTAssertEqual(root, ProjectPath.canonical(repo.path))
        let worktreeRepository = try await locking.repository(of: worktree)
        XCTAssertEqual(worktreeRepository, root, "a worktree is in its main checkout's repository")
        guard case .acquired(let first) = try locking.tryAcquire(repository: root, command: "swift test") else {
            return XCTFail("nothing held the lock")
        }
        let file = RepositoryLock.lockFile(for: root, in: locks)
        let token = try XCTUnwrap(first.environment[RepositoryLock.tokenVariable(forRoot: root)], "the hold's token is named for the root")
        XCTAssertEqual(first.environment.count, 1)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "\(getpid())\n\(token)\nlinkC verification: swift test\n")

        let fromTheWorktree = try locking.tryAcquire(repository: try await locking.repository(of: worktree), command: "swift test")
        guard case .held(let waiting) = fromTheWorktree else { return XCTFail("the worktree's try took the main checkout's lock") }
        XCTAssertEqual(waiting, .holder(RepositoryLock.Holder(pid: getpid(), command: "linkC verification: swift test")))

        first.release()
        guard case .acquired(let second) = try locking.tryAcquire(repository: root, command: "swift test") else {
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

        let attempt = try LiveRepositoryLocking(directory: locks).tryAcquire(repository: root, command: "swift test")

        guard case .held = attempt else { return XCTFail("a verification passed for part of the outer run") }
    }
}


/// A verification that waits for a repository a worker keeps taking back to back still gets it: the
/// verification looks as often as the worker's `linkc exclusive` does, so each time the worker lets go it
/// has about as good a chance as the worker.
final class VerificationLockFairnessTests: XCTestCase {
    private var folder: URL!
    private var root: String!
    private var looper: Process?
    private var stopFile: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-fairness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("repo"), withIntermediateDirectories: true)
        let git = try XCTUnwrap(GitClient.resolveGit(), "git was not found")
        let repo = folder.appendingPathComponent("repo")
        for arguments in [["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"]] {
            let result = try LiveProcessRunner.runCapturingSync(executable: git, args: ["-C", repo.path] + arguments, cwd: nil, timeout: 30)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        root = ProjectPath.canonical(repo.path)
    }

    override func tearDown() {
        // The loop ends at its next turn; a command it started finishes first, so the folder outlives it.
        if let looper, looper.isRunning {
            try? Data().write(to: stopFile)
            let deadline = Date().addingTimeInterval(5)
            while looper.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if looper.isRunning { kill(looper.processIdentifier, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: RepositoryLock.lockFile(for: root, in: RepositoryLock.defaultDirectory))
        try? FileManager.default.removeItem(at: folder)
    }

    func testAVerificationGetsTheLockFromAWorkerThatKeepsTakingItBack() async throws {
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("linkc-cli")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cli.path), "linkc-cli was not built next to the tests")
        let counts = folder.appendingPathComponent("counts")
        stopFile = folder.appendingPathComponent("stop")
        let loop = Process()
        loop.executableURL = URL(fileURLWithPath: "/bin/sh")
        loop.arguments = ["-c", "while [ ! -e '\(stopFile.path)' ]; do echo x >> '\(counts.path)'; '\(cli.path)' exclusive -- /bin/sleep 0.15; done"]
        loop.currentDirectoryURL = folder.appendingPathComponent("repo")
        try loop.run()
        looper = loop
        let running = await eventually { (try? String(contentsOf: counts, encoding: .utf8))?.isEmpty == false }
        XCTAssertTrue(running, "the worker's loop started")

        let base = String(repeating: "b", count: 40)
        let runner = VerificationRunner(
            git: ScriptedGit(heads: [base]), runner: CommandStub(.success(ProcessResult(status: 1, stdout: "", stderr: ""))),
            shell: "/bin/zsh", locking: LiveRepositoryLocking())
        let tookIt = Counted()
        let progress = VerificationProgress(repositoryHeld: { _ in }, mayStart: {
            tookIt.set((try? String(contentsOf: counts, encoding: .utf8))?.split(separator: "\n").count ?? -1)
            return .start
        })
        let verification = Verification(branch: "task/x", baseSha: base, command: "run-tests", testPaths: ["T.swift"], timeoutSeconds: 5)

        let attempt = await runner.gate(verification, in: folder.appendingPathComponent("repo"), progress: progress)

        guard case .finished = attempt else { return XCTFail("it got the lock: \(attempt)") }
        let handoffs = try XCTUnwrap(tookIt.value)
        XCTAssertLessThanOrEqual(handoffs, 40, "the worker took the lock \(handoffs) times before the verification did")
    }

    private final class Counted: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int?
        func set(_ value: Int) { lock.withLock { stored = value } }
        var value: Int? { lock.withLock { stored } }
    }

    private func eventually(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
