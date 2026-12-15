import Foundation

/// What starting a gate or a verification came to.
public enum VerificationAttempt: Equatable, Sendable {
    /// It ran, or could not run for a reason of its own; the verdict says which.
    case finished(Verdict)
    /// Another run holds the repository, so nothing started and nothing was waited for. `holder` names the
    /// run, for the task's status; the same call later may find it free.
    case repositoryHeld(holder: String)
}

/// Runs a task's verification and turns every outcome into a `VerificationAttempt`. The relay depends on
/// this protocol so tests can script verdicts.
public protocol TaskVerifier: Sendable {
    /// Checks that the tests fail at base. `passed` means they ran and failed (exit 1–125).
    /// `onStart` is called once the run has the repository, before it does anything: never when the
    /// repository is held.
    func gate(_ verification: Verification, in workspace: URL, onStart: @escaping @Sendable () -> Void) async -> VerificationAttempt
    /// Checks that the tests pass at `sha`, unchanged since base.
    func verify(_ verification: Verification, sha: String, in workspace: URL, onStart: @escaping @Sendable () -> Void) async -> VerificationAttempt
}

public struct VerificationRunner: TaskVerifier {
    let git: any GitInspecting
    let runner: any ProcessRunner
    let shell: String
    let locking: any RepositoryLocking

    public init(
        git: any GitInspecting = GitClient(),
        runner: any ProcessRunner = LiveProcessRunner(),
        shell: String = ShellResolver.loginShell(),
        locking: any RepositoryLocking = LiveRepositoryLocking()
    ) {
        self.git = git
        self.runner = runner
        self.shell = shell
        self.locking = locking
    }

    /// Seven characters — the abbreviation every message and reason uses.
    public static func short(_ sha: String) -> String { String(sha.prefix(7)) }

    /// Protected automatically alongside `test_paths` (D18c): a worker cannot drop a protected
    /// test by editing the harness that runs it instead of the file itself. The xcodeproj entry
    /// is a glob pathspec — `changedFiles` passes it straight to `git diff`, which matches it
    /// against any project in the workspace.
    private static let harnessProtectedPaths = ["Package.swift", "*.xcodeproj/project.pbxproj"]

    public func gate(_ v: Verification, in root: URL, onStart: @escaping @Sendable () -> Void) async -> VerificationAttempt {
        await exclusively(in: root, command: v.command, ifNotTaken: "gate failed: ", onStart: onStart) {
            await self.runGate(v, in: root, environment: $0)
        }
    }

    public func verify(_ v: Verification, sha: String, in root: URL, onStart: @escaping @Sendable () -> Void) async -> VerificationAttempt {
        await exclusively(in: root, command: v.command, ifNotTaken: "", onStart: onStart) {
            await self.runVerify(v, sha: sha, in: root, environment: $0)
        }
    }

    /// Everything a gate or verification does runs under its repository's lock, checks included: a worker
    /// that commits while another run holds the lock is found by the checks that follow, not before them.
    /// The lock is the one `linkc exclusive` takes, so a verification never runs beside a worker's full suite.
    /// It is tried once, never waited for: a verification that waited would hold its workspace's slot for as
    /// long as the other run lasts, and the workspace would stand still behind it.
    private func exclusively(
        in root: URL, command: String, ifNotTaken prefix: String, onStart: @Sendable () -> Void,
        _ run: ([String: String]) async -> Verdict
    ) async -> VerificationAttempt {
        let hold: any RepositoryHold
        do {
            switch try await locking.tryAcquire(repositoryOf: root, command: command) {
            case .acquired(let taken): hold = taken
            case .held(let waiting): return .repositoryHeld(holder: waiting.named)
            }
        } catch {
            return .finished(.notRun(reason: "\(prefix)could not take the repository lock: \(Self.describe(error))"))
        }
        defer { hold.release() }
        onStart()
        return .finished(await run(hold.environment))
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
