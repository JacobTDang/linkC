import Foundation

/// The git questions linkC asks. Synchronous: each is one short local git command, and the
/// MCP stdio server that asks some of them has no async context.
public protocol GitInspecting: Sendable {
    func headSha(in workspace: URL) throws -> String
    /// The full 40-character SHA of `rev`; throws when `rev` is not a commit.
    func resolveCommit(_ rev: String, in workspace: URL) throws -> String
    /// `git status --porcelain` with linkC's own `.linkc` directory excluded.
    func statusPorcelain(in workspace: URL) throws -> String
    /// `statusPorcelain` with each untracked file on a line of its own, not folded into its folder, and the
    /// files the repository ignores left out; so are the files under any folder of that name, wherever it is.
    func statusPorcelainListingUntrackedFiles(in workspace: URL, excludingFolders: [String]) throws -> String
    func isAncestor(_ ancestor: String, of descendant: String, in workspace: URL) throws -> Bool
    /// Which of `paths` differ between the two commits.
    func changedFiles(_ paths: [String], from: String, to: String, in workspace: URL) throws -> [String]
    func fileExists(_ path: String, at rev: String, in workspace: URL) throws -> Bool
    /// The checkout that has `branch` (a name or a full `refs/heads/` ref) checked out, or nil when none
    /// does. Throws when the only checkout holding it is missing its folder.
    func worktree(holding branch: String, in workspace: URL) throws -> URL?
    /// The newest `limit` commits on HEAD whose commit time is at or after `since`, the count of all of them, and
    /// the branch HEAD is on.
    func recentCommits(since: Date, limit: Int, in workspace: URL) throws -> CommitLog
}

/// What `recentCommits` read: at most its `limit` of commits, newest first, out of `total`.
public struct CommitLog: Equatable, Sendable {
    /// nil when HEAD is detached.
    public let branch: String?
    public let commits: [GitCommit]
    public let total: Int

    public init(branch: String?, commits: [GitCommit], total: Int) {
        self.branch = branch
        self.commits = commits
        self.total = total
    }
}

/// One commit as `git log` names it.
public struct GitCommit: Equatable, Sendable {
    public let sha: String
    public let subject: String

    public init(sha: String, subject: String) {
        self.sha = sha
        self.subject = subject
    }
}

extension GitInspecting {
    /// One `git status --porcelain` call, split into tracked-change lines and untracked
    /// (un-ignored) paths — porcelain excludes ignored paths by default, so every `"??"` line
    /// is exactly that.
    private func parsedStatus(in workspace: URL) throws -> (tracked: [Substring], untracked: [String]) {
        var tracked: [Substring] = []
        var untracked: [String] = []
        for line in try statusPorcelain(in: workspace).split(separator: "\n") {
            if line.hasPrefix("??") {
                untracked.append(String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces))
            } else {
                tracked.append(line)
            }
        }
        return (tracked, untracked)
    }

    /// True when no TRACKED file differs from HEAD/the index (D18a). An untracked, un-ignored
    /// file does not count; see `untrackedFiles`.
    public func isClean(in workspace: URL) throws -> Bool {
        try parsedStatus(in: workspace).tracked.isEmpty
    }

    /// Untracked, un-ignored paths — never a clean-tree failure on their own (D18a); callers
    /// surface them as a warning instead.
    public func untrackedFiles(in workspace: URL) throws -> [String] {
        try parsedStatus(in: workspace).untracked
    }

    /// `isClean` and `untrackedFiles` from a single `git status --porcelain` call, for a caller
    /// that wants both without asking git twice.
    public func cleanStatus(in workspace: URL) throws -> (clean: Bool, untracked: [String]) {
        let status = try parsedStatus(in: workspace)
        return (status.tracked.isEmpty, status.untracked)
    }

    /// Paths named by `git status --porcelain`; for a rename, the new path.
    public func modifiedFiles(in workspace: URL) throws -> [String] {
        GitClient.modifiedFiles(inPorcelain: try statusPorcelain(in: workspace))
    }
}

public struct GitClient: GitInspecting {
    public static let candidatePaths = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]

    let gitPath: String?
    let timeout: TimeInterval

    public init(timeout: TimeInterval = 10, gitPath: String? = GitClient.resolveGit()) {
        self.timeout = timeout
        self.gitPath = gitPath
    }

    public static func resolveGit() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// True when `workspace` or one of its ancestors holds a `.git` entry — a directory, or the
    /// file a linked worktree uses. A folder outside any repository is an answer, not an error.
    public static func isRepository(_ workspace: URL) -> Bool {
        repositoryTop(of: workspace) != nil
    }

    /// The folder holding the `.git` entry of the repository `workspace` is in, or nil outside one.
    /// The paths `git status --porcelain` prints are relative to it.
    public static func repositoryTop(of workspace: URL) -> URL? {
        var path = (workspace.path as NSString).standardizingPath
        while true {
            if FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(".git")) {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty { return nil }
            path = parent
        }
    }

    /// The paths a `git status --porcelain` output names; for a rename, the new path.
    public static func modifiedFiles(inPorcelain porcelain: String) -> [String] {
        porcelain.split(separator: "\n").compactMap { line in
            let text = String(line)
            guard text.count >= 4 else { return nil }
            var path = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return path.isEmpty ? nil : path
        }
    }

    public func headSha(in workspace: URL) throws -> String {
        try output(["rev-parse", "HEAD"], in: workspace)
    }

    public func resolveCommit(_ rev: String, in workspace: URL) throws -> String {
        let args = ["rev-parse", "--verify", "--quiet", "\(rev)^{commit}"]
        let result = try git(args, in: workspace)
        switch result.status {
        case 0: return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        case 1: throw LinkCError.process("'\(rev)' is not a commit")
        default: throw failure(result, args)
        }
    }

    /// Takes no optional locks, so linkC's look never makes an agent's own commit fail on `index.lock`, and
    /// names a path as it is spelled instead of as an escaped, quoted string when it has non-ASCII characters.
    public func statusPorcelain(in workspace: URL) throws -> String {
        try output(["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain", "--", ".", ":(exclude).linkc"], in: workspace)
    }

    public func statusPorcelainListingUntrackedFiles(in workspace: URL, excludingFolders folders: [String]) throws -> String {
        try output(["--no-optional-locks", "-c", "core.quotepath=false", "status", "--porcelain", "--untracked-files=all",
                    "--", ".", ":(exclude).linkc"] + folders.map { ":(exclude,glob)**/\($0)/**" }, in: workspace)
    }

    public func isAncestor(_ ancestor: String, of descendant: String, in workspace: URL) throws -> Bool {
        let args = ["merge-base", "--is-ancestor", ancestor, descendant]
        let result = try git(args, in: workspace)
        switch result.status {
        case 0: return true
        case 1: return false
        default: throw failure(result, args)
        }
    }

    public func changedFiles(_ paths: [String], from: String, to: String, in workspace: URL) throws -> [String] {
        try output(["diff", "--name-only", from, to, "--"] + paths, in: workspace)
            .split(separator: "\n").map(String.init)
    }

    public func fileExists(_ path: String, at rev: String, in workspace: URL) throws -> Bool {
        // `cat-file -e` exits 128 for a missing path — the same status as a real error.
        // `ls-tree` exits 0 and prints nothing.
        !(try output(["ls-tree", "--name-only", rev, "--", path], in: workspace)).isEmpty
    }

    /// The checkout that has `branch` (a name, or a full `refs/heads/` ref) checked out: a linked
    /// worktree, or the main one. nil when no checkout holds it. A worktree whose folder is gone
    /// throws rather than handing back a path nothing can run in.
    public func worktree(holding branch: String, in workspace: URL) throws -> URL? {
        let expectedRef = branch.hasPrefix("refs/heads/") ? branch : "refs/heads/\(branch)"
        let text = try output(["worktree", "list", "--porcelain"], in: workspace)
        // Records are blank-line separated; each starts with its `worktree <path>` line. A stale record
        // (folder gone) can sit beside a live one for the same branch (`worktree add -f`): prefer the live.
        var missing: String?
        for record in text.components(separatedBy: "\n\n") {
            var path: String?
            var ref: String?
            var prunable = false
            for line in record.split(separator: "\n") {
                if line.hasPrefix("worktree ") { path = String(line.dropFirst("worktree ".count)) }
                else if line.hasPrefix("branch ") { ref = String(line.dropFirst("branch ".count)) }
                else if line == "prunable" || line.hasPrefix("prunable ") { prunable = true }
            }
            guard ref == expectedRef, let path else { continue }
            if prunable || !FileManager.default.fileExists(atPath: path) {
                missing = path
                continue
            }
            return URL(fileURLWithPath: path)
        }
        if let missing {
            throw LinkCError.process(
                "the worktree for \(branch) at \(missing) is missing — restore its folder, or run git worktree prune if it was deleted")
        }
        return nil
    }

    public func recentCommits(since: Date, limit: Int, in workspace: URL) throws -> CommitLog {
        // `@<seconds>` is git's own form for a moment in time, read the same in every time zone.
        let sinceArg = "--since=@\(Int(since.timeIntervalSince1970.rounded(.down)))"
        let branchArgs = ["symbolic-ref", "--short", "-q", "HEAD"]
        let branchResult = try git(branchArgs, in: workspace)
        let branch: String?
        switch branchResult.status {
        case 0: branch = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        case 1: branch = nil // detached
        default: throw failure(branchResult, branchArgs)
        }
        let countText = try output(["rev-list", "--count", sinceArg, "HEAD"], in: workspace)
        guard let total = Int(countText) else {
            throw LinkCError.parse("git rev-list --count printed '\(countText)', not a count")
        }
        guard total > 0 else { return CommitLog(branch: branch, commits: [], total: 0) }
        // A user's `log.showSignature` would print each signed commit's check among the lines. Each commit is one
        // line, its sha and subject split by a unit separator, which a subject cannot hold.
        let text = try output(["log", "--no-show-signature", "--max-count=\(limit)", sinceArg, "--format=%H%x1f%s", "HEAD"],
                              in: workspace)
        let commits = try text.split(separator: "\n").map { line in
            let parts = line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw LinkCError.parse("git log printed a line with no subject: \(line)")
            }
            return GitCommit(sha: String(parts[0]), subject: String(parts[1]))
        }
        return CommitLog(branch: branch, commits: commits, total: total)
    }

    private func git(_ args: [String], in workspace: URL) throws -> ProcessResult {
        guard let gitPath else {
            throw LinkCError.process("git not found (looked in \(Self.candidatePaths.joined(separator: ", ")))")
        }
        do {
            return try LiveProcessRunner.runCapturingSync(executable: gitPath, args: args, cwd: workspace, timeout: timeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            // A bare `ProcessRunnerError` has no `LocalizedError` conformance — left to escape,
            // it renders as an opaque "error 0." in verdicts and MCP output (D17).
            throw LinkCError.process("git \(args.first ?? "") timed out after \(seconds)s")
        }
    }

    /// stdout of a git command that must exit 0, minus trailing newlines. Leading spaces are
    /// kept: they are part of porcelain status lines (" M path").
    private func output(_ args: [String], in workspace: URL) throws -> String {
        let result = try git(args, in: workspace)
        guard result.status == 0 else { throw failure(result, args) }
        var text = result.stdout
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    private func failure(_ result: ProcessResult, _ args: [String]) -> LinkCError {
        let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return LinkCError.process("git \(args.joined(separator: " ")) exited \(result.status)\(reason.isEmpty ? "" : ": \(reason)")")
    }
}
