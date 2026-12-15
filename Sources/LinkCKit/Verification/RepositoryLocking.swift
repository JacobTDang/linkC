import Foundation

/// A taken repository lock, to give back.
public protocol RepositoryHold: Sendable {
    /// What a command run under the hold is given in its environment: the token that tells a
    /// `linkc exclusive` inside it that it is part of this run.
    var environment: [String: String] { get }
    func release()
}

extension RepositoryLock: RepositoryHold {}

/// What one try at a repository's lock came to.
public enum RepositoryLockAttempt: Sendable {
    case acquired(any RepositoryHold)
    /// Another run holds it; nothing was taken.
    case held(RepositoryLock.Waiting)
}

/// How a verification takes its repository's lock. The runner depends on this protocol so tests can
/// script a held lock, a failure, and the order of events.
public protocol RepositoryLocking: Sendable {
    /// What names the repository `folder` is in: the key its lock is taken under. Asked once per wait, not
    /// once per try, because working it out runs git.
    func repository(of folder: URL) async throws -> String
    /// Takes the lock of `repository` if no other run holds it, and says who does if one does. Never waits;
    /// whoever wants to wait tries again. `command` is what will run, for the holder record other runs read.
    func tryAcquire(repository: String, command: String) throws -> RepositoryLockAttempt
}

/// The lock `linkc exclusive` takes, for the repository's root found with git.
public struct LiveRepositoryLocking: RepositoryLocking {
    let directory: URL
    let runner: any ProcessRunner
    let git: String?

    public init(
        directory: URL = RepositoryLock.defaultDirectory, runner: any ProcessRunner = LiveProcessRunner(),
        git: String? = GitClient.resolveGit()
    ) {
        self.directory = directory
        self.runner = runner
        self.git = git
    }

    public func repository(of folder: URL) async throws -> String {
        try await SharedBrowser.repositoryRoot(of: folder.path, runner: runner, git: git)
    }

    public func tryAcquire(repository: String, command: String) throws -> RepositoryLockAttempt {
        // No inherited token: nothing linkC verifies is part of someone else's run.
        switch try RepositoryLock.tryAcquire(root: repository, command: "linkC verification: \(command)", in: directory, environment: [:]) {
        case .acquired(let lock): return .acquired(lock)
        case .held(let waiting): return .held(waiting)
        }
    }
}
