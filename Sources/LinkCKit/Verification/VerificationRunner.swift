import Foundation

/// What a gate or a verification came to.
public enum VerificationAttempt: Equatable, Sendable {
    /// It ran, or could not run for a reason of its own; the verdict says which.
    case finished(Verdict)
    /// Its wait for the repository ended before it started, so nothing ran: it was cancelled, or its caller
    /// said it is not wanted any more.
    case stopped
}

/// The caller's answer when a run that holds the repository asks to start.
public enum VerificationStart: Sendable, Equatable {
    /// Go ahead.
    case start
    /// Not now (no room for another run): the run gives the repository back and asks again after a poll.
    case notNow
    /// Never: nobody wants this run any more (its task ended, its caller is gone). The wait ends.
    case stop
}

/// What the relay hears of a verification before it has a verdict: who is in its way while it waits for
/// the repository, and the moment it holds the repository and wants to start.
public struct VerificationProgress: Sendable {
    /// A look found the repository held. `holder` names who, for a person ("1234 (swift test)", or "another
    /// run"), and is nil while the lock file names no one yet. Called at the first look that finds it held and
    /// again when the named holder changes, not at every look; a run that never calls it found the
    /// repository free at its first look.
    public var repositoryHeld: @Sendable (_ holder: String?) -> Void
    /// The run has the repository and asks to start.
    public var mayStart: @Sendable () async -> VerificationStart

    public init(repositoryHeld: @escaping @Sendable (String?) -> Void, mayStart: @escaping @Sendable () async -> VerificationStart) {
        self.repositoryHeld = repositoryHeld
        self.mayStart = mayStart
    }

    /// For a caller with nothing to hear: it starts as soon as it can.
    public static let none = VerificationProgress(repositoryHeld: { _ in }, mayStart: { .start })
}

/// Runs a task's verification and turns every outcome into a `VerificationAttempt`. The relay depends on
/// this protocol so tests can script verdicts.
public protocol TaskVerifier: Sendable {
    /// Checks that the tests fail at base. `passed` means they ran and failed (exit 1–125). Waits for the
    /// repository's lock off the caller's actor, and stops with `.stopped` when the calling task is cancelled.
    func gate(_ verification: Verification, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt
    /// Checks that the tests pass at `sha`, unchanged since base.
    func verify(_ verification: Verification, sha: String, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt
}

public struct VerificationRunner: TaskVerifier {
    let git: any GitInspecting
    let runner: any ProcessRunner
    let shell: String
    let locking: any RepositoryLocking
    let pollInterval: Duration
    let unrecordedAfter: Duration

    public init(
        git: any GitInspecting = GitClient(),
        runner: any ProcessRunner = LiveProcessRunner(),
        shell: String = ShellResolver.loginShell(),
        locking: any RepositoryLocking = LiveRepositoryLocking(),
        pollInterval: Duration = RepositoryLock.pollInterval,
        unrecordedAfter: Duration = RepositoryLock.unrecordedAfter
    ) {
        self.git = git
        self.runner = runner
        self.shell = shell
        self.locking = locking
        self.pollInterval = pollInterval
        self.unrecordedAfter = unrecordedAfter
    }

    /// Seven characters — the abbreviation every message and reason uses.
    public static func short(_ sha: String) -> String { String(sha.prefix(7)) }

    /// Protected automatically alongside `test_paths` (D18c): a worker cannot drop a protected
    /// test by editing the harness that runs it instead of the file itself. The xcodeproj entry
    /// is a glob pathspec — `changedFiles` passes it straight to `git diff`, which matches it
    /// against any project in the workspace.
    private static let harnessProtectedPaths = ["Package.swift", "*.xcodeproj/project.pbxproj"]

    public func gate(_ v: Verification, in root: URL, progress: VerificationProgress) async -> VerificationAttempt {
        await exclusively(in: root, command: v.command, ifNotTaken: "gate failed: ", progress: progress) {
            await self.runGate(v, in: root, environment: $0)
        }
    }

    public func verify(_ v: Verification, sha: String, in root: URL, progress: VerificationProgress) async -> VerificationAttempt {
        await exclusively(in: root, command: v.command, ifNotTaken: "", progress: progress) {
            await self.runVerify(v, sha: sha, in: root, environment: $0)
        }
    }

    /// Everything a gate or verification does runs under its repository's lock, checks included: a worker
    /// that commits while another run holds the lock is found by the checks that follow, not before them.
    /// The lock is the one `linkc exclusive` takes, so a verification never runs beside a worker's full suite.
    ///
    /// A held lock is waited for here, by looking again every `pollInterval`: the interval `linkc exclusive`
    /// uses, so that a verification is no more often last to find the lock free than a worker's own run is.
    /// The caller is told who holds it, and asked whether the run may start once it has the lock; a run it
    /// has no room for gives the lock back and asks again at the next look. The wait ends with `.stopped`
    /// when the calling task is cancelled.
    private func exclusively(
        in root: URL, command: String, ifNotTaken prefix: String, progress: VerificationProgress,
        _ run: ([String: String]) async -> Verdict
    ) async -> VerificationAttempt {
        func couldNotLock(_ error: Error) -> VerificationAttempt {
            .finished(.notRun(reason: "\(prefix)could not take the repository lock: \(Self.describe(error))"))
        }
        let repository: String
        do {
            repository = try await locking.repository(of: root)
        } catch {
            return couldNotLock(error)
        }
        var announcer = HolderAnnouncer(unrecordedAfter: unrecordedAfter)
        while !Task.isCancelled {
            do {
                switch try locking.tryAcquire(repository: repository, command: command) {
                case .acquired(let hold):
                    defer { hold.release() }
                    switch await progress.mayStart() {
                    case .start: return .finished(await run(hold.environment))
                    case .notNow: break
                    case .stop: return .stopped
                    }
                case .held(let waiting):
                    if let announcement = announcer.look(at: waiting) { progress.repositoryHeld(announcement.holder) }
                }
            } catch {
                return couldNotLock(error)
            }
            do {
                try await Task.sleep(for: pollInterval)
            } catch {
                break
            }
        }
        return .stopped
    }

    /// Decides when what a wait found is worth telling the caller: at the first look that finds the lock held,
    /// and again when the holder changes. A holder the lock file does not name is named only once that has
    /// lasted `unrecordedAfter` (a holder that has only just taken the lock has not written its record yet).
    private struct HolderAnnouncer {
        struct Announcement { let holder: String? }

        let unrecordedAfter: Duration
        private var toldAny = false
        private var told: String?
        private var unrecordedSince: ContinuousClock.Instant?

        init(unrecordedAfter: Duration) { self.unrecordedAfter = unrecordedAfter }

        mutating func look(at waiting: RepositoryLock.Waiting) -> Announcement? {
            var name: String?
            switch waiting {
            case .holder:
                unrecordedSince = nil
                name = waiting.named
            case .unrecorded:
                let since = unrecordedSince ?? ContinuousClock.now
                unrecordedSince = since
                if ContinuousClock.now - since >= unrecordedAfter { name = waiting.named }
            }
            guard !toldAny || (name != nil && name != told) else { return nil }
            toldAny = true
            if let name { told = name }
            return Announcement(holder: name)
        }
    }

    private func runGate(_ v: Verification, in root: URL, environment: [String: String]) async -> Verdict {
        let workspace: URL
        switch await checkoutHolding(v.branch, in: root) {
        case .success(let found): workspace = found
        case .failure(let error): return .notRun(reason: "gate failed: \(Self.lookupFailure(v.branch, error))")
        }
        let before = await offGitThread { self.checkout(v.baseSha, label: "base ", in: workspace) }
        if let problem = before.problem {
            return .notRun(reason: "gate failed: \(problem)")
        }
        let result: ProcessResult
        do {
            result = try await execute(v, in: workspace, environment: environment)
        } catch {
            return .notRun(reason: "gate failed: \(Self.describe(error))", sha: v.baseSha)
        }
        let after = await offGitThread { self.checkout(v.baseSha, label: "base ", in: workspace) }
        if after.problem != nil {
            return Self.verdict(result, sha: v.baseSha, reason: "gate failed: workspace changed during the gate")
        }
        let warning = Self.warningText(for: before.untracked + after.untracked)
        if let signal = result.signal {
            return Self.verdict(result, sha: v.baseSha, reason: "gate failed: command was killed (signal \(signal))", warning: warning)
        }
        switch result.status {
        case 1...125:
            return Self.verdict(result, sha: v.baseSha, reason: nil, warning: warning)
        case 0:
            return Self.verdict(result, sha: v.baseSha, reason: "tests already pass at \(Self.short(v.baseSha)); brief refused", warning: warning)
        case 126, 127:
            return Self.verdict(result, sha: v.baseSha, reason: "gate failed: command could not run (exit \(result.status))", warning: warning)
        default:
            return Self.verdict(result, sha: v.baseSha, reason: "gate failed: command was killed (exit \(result.status))", warning: warning)
        }
    }

    private func runVerify(_ v: Verification, sha: String, in root: URL, environment: [String: String]) async -> Verdict {
        let workspace: URL
        switch await checkoutHolding(v.branch, in: root) {
        case .success(let found): workspace = found
        case .failure(let error): return .notRun(reason: Self.lookupFailure(v.branch, error))
        }
        let before = await offGitThread { self.checkout(sha, label: "", in: workspace) }
        if let problem = before.problem {
            return .notRun(reason: problem)
        }
        do {
            guard try await offGitThreadThrowing({ try self.git.isAncestor(v.baseSha, of: sha, in: workspace) }) else {
                return .notRun(reason: "\(Self.short(sha)) does not descend from base \(Self.short(v.baseSha))")
            }
            // Before the command: modified tests (and the harness that runs them) must never run.
            let changed = try await offGitThreadThrowing({
                try self.git.changedFiles(
                    v.testPaths + Self.harnessProtectedPaths, from: v.baseSha, to: sha, in: workspace
                )
            })
            guard changed.isEmpty else {
                return .notRun(reason: "test files modified: \(changed.joined(separator: ", "))")
            }
        } catch {
            return .notRun(reason: Self.describe(error))
        }
        let result: ProcessResult
        do {
            result = try await execute(v, in: workspace, environment: environment)
        } catch {
            return .notRun(reason: Self.describe(error), sha: sha)
        }
        let after = await offGitThread { self.checkout(sha, label: "", in: workspace) }
        if after.problem != nil {
            return Self.verdict(result, sha: sha, reason: "workspace changed during verification")
        }
        let warning = Self.warningText(for: before.untracked + after.untracked)
        let reason: String?
        if let signal = result.signal {
            reason = "tests failed at \(Self.short(sha)) (signal \(signal))"
        } else if result.status == 126 || result.status == 127 {
            reason = "command could not run at \(Self.short(sha)) (exit \(result.status))"
        } else if result.status != 0 {
            reason = "tests failed at \(Self.short(sha)) (exit \(result.status))"
        } else {
            reason = nil
        }
        return Self.verdict(result, sha: sha, reason: reason, warning: warning)
    }

    /// One checkout check's outcome. `problem` is non-nil only for a HEAD mismatch or a TRACKED
    /// change (D18a) — either stops the run. `untracked` is informational and never stops it.
    private struct CheckoutStatus {
        let problem: String?
        let untracked: [String]
    }

    private func checkout(_ expected: String, label: String, in workspace: URL) -> CheckoutStatus {
        do {
            let head = try git.headSha(in: workspace)
            guard head == expected else {
                return CheckoutStatus(
                    problem: "HEAD is \(Self.short(head)), expected \(label)\(Self.short(expected))", untracked: []
                )
            }
            let status = try git.cleanStatus(in: workspace)
            guard status.clean else { return CheckoutStatus(problem: "working tree is not clean", untracked: []) }
            return CheckoutStatus(problem: nil, untracked: status.untracked)
        } catch {
            return CheckoutStatus(problem: Self.describe(error), untracked: [])
        }
    }

    /// The checkout a task's branch lives in: the git worktree that has it checked out, so parallel
    /// work kept in `.worktrees/` is gated and verified where its commits are, else the project root.
    /// A lookup that fails is the verdict's reason, not a fallback to the root: the root's own HEAD
    /// check would only report a mismatch that hides the cause.
    private func checkoutHolding(_ branch: String, in root: URL) async -> Result<URL, Error> {
        await offGitThread {
            Result { try self.git.worktree(holding: branch, in: root) ?? root }
        }
    }

    private static func lookupFailure(_ branch: String, _ error: Error) -> String {
        "couldn't find the checkout for \(branch): \(describe(error))"
    }

    /// Runs synchronous git work off the calling thread. `gate`/`verify` are `async`, and a
    /// direct `git` call otherwise blocks whatever thread runs them — a Swift-concurrency
    /// cooperative-pool thread for the whole subprocess, when reached through a `Task` (D19b,
    /// same root cause as D19a's `ProcessRunner` fix).
    private func offGitThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    /// The throwing counterpart of `offGitThread`, for the git calls that can fail.
    private func offGitThreadThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func execute(_ v: Verification, in workspace: URL, environment: [String: String]) async throws -> ProcessResult {
        // A login shell loads PATH and dotfiles; a GUI app's inherited PATH cannot find `swift`. The command
        // runs inside this run's hold of the repository, and is given its token: a `linkc exclusive` in it
        // goes ahead.
        try await runner.runCapturing(shell, args: ["-l", "-c", v.command], cwd: workspace,
                                      env: environment,
                                      timeout: TimeInterval(v.timeoutSeconds))
    }

    /// D18a: an untracked, un-ignored file is never a failure reason on its own — folded into
    /// `nil` when there is none, sorted and deduplicated across the before/after checkout checks.
    private static func warningText(for untracked: [String]) -> String? {
        let files = Set(untracked).sorted()
        return files.isEmpty ? nil : "left untracked: \(files.joined(separator: ", "))"
    }

    /// `passed` reflects only a real failure `reason`; an untracked-file `warning` rides along
    /// in the rendered text without flipping it.
    private static func verdict(_ r: ProcessResult, sha: String, reason: String?, warning: String? = nil) -> Verdict {
        let text: String?
        switch (reason, warning) {
        case let (reason?, warning?): text = "\(reason) (\(warning))"
        case let (reason?, nil): text = reason
        case let (nil, warning?): text = warning
        case (nil, nil): text = nil
        }
        return Verdict(
            passed: reason == nil, sha: sha, exitStatus: r.status, reason: text,
            stdoutTail: String(r.stdout.suffix(Verdict.tailLimit)),
            stderrTail: String(r.stderr.suffix(Verdict.tailLimit))
        )
    }

    private static func describe(_ error: Error) -> String {
        if let timeout = error as? ProcessRunnerError, case .timedOut(let seconds) = timeout {
            return "timed out after \(seconds)s"
        }
        return error.localizedDescription
    }
}
