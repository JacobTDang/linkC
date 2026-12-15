import Foundation

/// A git worktree a worker can work in.
public struct ProvidedWorktree: Equatable, Sendable {
    /// The worktree's folder, canonical.
    public let path: String
    /// True when this request made it; false when the branch already had one.
    public let created: Bool

    public init(path: String, created: Bool) {
        self.path = path
        self.created = created
    }
}

/// Why a worktree could not be found or made. Each case says what to change.
public enum WorktreeRefusal: Error, Equatable, Sendable, LocalizedError {
    case invalidBranch(String)
    case invalidBase(String)
    case notARepository(String)
    case branchInProjectRoot(branch: String, root: String)
    case branchInMainWorktree(branch: String, root: String)
    case bareRepository(String)
    case pathTaken(path: String, branch: String)
    case baseForExistingBranch(base: String, branch: String)
    case gitFailed(command: String, status: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case .invalidBranch(let name):
            return name.isEmpty
                ? "worktree is empty. Name the branch the worker should work on."
                : "worktree '\(name)' is not a branch name git accepts."
        case .invalidBase(let base):
            return "base '\(base)' is not a revision: a name that begins with '-' would be read as an option."
        case .notARepository(let folder):
            return "\(folder) is not a git repository, so there is no worktree to find or make there."
        case .branchInProjectRoot(let branch, let root):
            return "branch \(branch) is checked out in the project root (\(root)); a worktree needs a branch the root does not hold. Pick another branch, or delegate without worktree."
        case .branchInMainWorktree(let branch, let root):
            return "branch \(branch) is checked out in the repository's main worktree (\(root)), which a worker cannot be given; pick another branch, or delegate without worktree."
        case .bareRepository(let path):
            return "\(path) is a bare repository, so there is no main worktree to keep .worktrees in."
        case .pathTaken(let path, let branch):
            return "\(path) exists and is not a worktree of \(branch); move it away, or name another branch."
        case .baseForExistingBranch(let base, let branch):
            return "base '\(base)' only starts a new branch, and \(branch) already exists. Omit base, or name a new branch."
        case .gitFailed(let command, let status, let stderr):
            return "\(command) exited \(status)\(stderr.isEmpty ? "" : ": \(stderr)")"
        }
    }
}

/// Finds or makes the worktree a delegated task's worker works in.
public protocol WorktreeProvisioning: Sendable {
    /// The worktree that has `branch` checked out, made when none has: at
    /// `<main worktree>/.worktrees/<branch with / as ->`, where the main worktree is the repository's first,
    /// whichever worktree `projectRoot` is; on a new branch started at `base` (HEAD of `projectRoot` when nil),
    /// or on the branch where it exists. Throws `WorktreeRefusal`, or the git error from looking.
    func provide(branch: String, base: String?, in projectRoot: String) throws -> ProvidedWorktree
}

/// `WorktreeProvisioning` through git. `run` runs one git command in a folder, as
/// `LiveProcessRunner.runCapturingSync` does; `git` answers which worktree holds a branch.
public struct GitWorktrees: WorktreeProvisioning {
    public typealias Run = @Sendable (_ args: [String], _ folder: URL) throws -> ProcessResult

    /// `git worktree add` checks out a whole tree, which takes a while in a large repository.
    static let addTimeout: TimeInterval = 120
    static let lookTimeout: TimeInterval = 10

    private let git: any GitInspecting
    private let run: Run
    private let pathExists: @Sendable (String) -> Bool

    public init(
        git: any GitInspecting = GitClient(),
        run: @escaping Run = GitWorktrees.liveRun,
        pathExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        self.git = git
        self.run = run
        self.pathExists = pathExists
    }

    public static let liveRun: Run = { args, folder in
        guard let git = GitClient.resolveGit() else {
            throw LinkCError.process("git not found (looked in \(GitClient.candidatePaths.joined(separator: ", ")))")
        }
        let timeout = args.starts(with: ["worktree", "add"]) ? addTimeout : lookTimeout
        do {
            return try LiveProcessRunner.runCapturingSync(executable: git, args: args, cwd: folder, timeout: timeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            throw LinkCError.process("git \(args.prefix(2).joined(separator: " ")) timed out after \(seconds)s")
        }
    }

    public func provide(branch rawBranch: String, base rawBase: String?, in projectRoot: String) throws -> ProvidedWorktree {
        let branch = rawBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, !branch.hasPrefix("-") else { throw WorktreeRefusal.invalidBranch(branch) }
        let base = rawBase?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let base, base.isEmpty || base.hasPrefix("-") { throw WorktreeRefusal.invalidBase(base) }

        let root = URL(fileURLWithPath: projectRoot, isDirectory: true)
        // `check-ref-format` exits 1 for a name it refuses; any other status is git failing.
        let nameCheck = try run(["check-ref-format", "refs/heads/\(branch)"], root)
        switch nameCheck.status {
        case 0: break
        case 1: throw WorktreeRefusal.invalidBranch(branch)
        default: throw Self.failure("git check-ref-format", nameCheck)
        }
        let toplevel = try run(["rev-parse", "--show-toplevel"], root)
        guard toplevel.status == 0 else {
            // Only git's own words for a missing repository say that; any other failure is reported as it is.
            if toplevel.stderr.contains("not a git repository") { throw WorktreeRefusal.notARepository(projectRoot) }
            throw Self.failure("git rev-parse --show-toplevel", toplevel)
        }

        if let held = try git.worktree(holding: branch, in: root) {
            let heldPath = ProjectPath.canonical(held.path)
            let canonicalRoot = ProjectPath.canonical(projectRoot)
            guard heldPath != canonicalRoot else {
                throw WorktreeRefusal.branchInProjectRoot(branch: branch, root: canonicalRoot)
            }
            let main = try mainWorktree(in: root)
            guard main.isBare || heldPath != main.path else {
                throw WorktreeRefusal.branchInMainWorktree(branch: branch, root: main.path)
            }
            if let base { throw WorktreeRefusal.baseForExistingBranch(base: base, branch: branch) }
            return ProvidedWorktree(path: heldPath, created: false)
        }

        let exists = try branchExists(branch, in: root)
        if exists, let base { throw WorktreeRefusal.baseForExistingBranch(base: base, branch: branch) }

        // Only making a worktree needs somewhere to keep it: finding one needs no main checkout.
        let main = try mainWorktree(in: root)
        guard !main.isBare else { throw WorktreeRefusal.bareRepository(main.path) }
        let target = URL(fileURLWithPath: main.path, isDirectory: true).appendingPathComponent(".worktrees", isDirectory: true)
            .appendingPathComponent(branch.replacingOccurrences(of: "/", with: "-"), isDirectory: true).path
        guard !pathExists(target) else { throw WorktreeRefusal.pathTaken(path: target, branch: branch) }

        let add = exists
            ? ["worktree", "add", target, branch]
            : ["worktree", "add", "-b", branch, target, base ?? "HEAD"]
        let result = try run(add, root)
        guard result.status == 0 else { throw Self.failure("git worktree add", result) }
        return ProvidedWorktree(path: ProjectPath.canonical(target), created: true)
    }

    private static func failure(_ command: String, _ result: ProcessResult) -> WorktreeRefusal {
        .gitFailed(command: command, status: result.status, stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The repository's main worktree, canonical: the first entry `git worktree list --porcelain` gives, which is
    /// the same whichever worktree it is asked from. A bare repository has no checkout to keep `.worktrees` in,
    /// which `isBare` says.
    private func mainWorktree(in root: URL) throws -> (path: String, isBare: Bool) {
        let command = "git worktree list --porcelain"
        let listing = try run(["worktree", "list", "--porcelain"], root)
        guard listing.status == 0 else { throw Self.failure(command, listing) }
        let first = listing.stdout.components(separatedBy: "\n\n").first ?? ""
        let lines = first.split(separator: "\n").map(String.init)
        guard let entry = lines.first(where: { $0.hasPrefix("worktree ") }) else {
            throw WorktreeRefusal.gitFailed(command: command, status: listing.status, stderr: "no worktree in its output")
        }
        return (ProjectPath.canonical(String(entry.dropFirst("worktree ".count))), lines.contains("bare"))
    }

    /// Whether the local branch `branch` exists. `rev-parse --verify --quiet` exits 1 for a ref it does not
    /// have; any other failure is a real one.
    private func branchExists(_ branch: String, in root: URL) throws -> Bool {
        let result = try run(["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], root)
        switch result.status {
        case 0: return true
        case 1: return false
        default:
            throw Self.failure("git rev-parse --verify refs/heads/\(branch)", result)
        }
    }
}
