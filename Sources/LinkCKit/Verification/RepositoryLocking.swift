import Foundation

/// A taken repository lock, to give back.
public protocol RepositoryHold: Sendable {
    /// What a command run under the hold is given in its environment: the token that tells a
    /// `linkc exclusive` inside it that it is part of this run.
    var environment: [String: String] { get }
    func release()
}

extension RepositoryLock: RepositoryHold {}

/// How a verification takes its repository's lock. The runner depends on this protocol so tests can
/// script a held lock, a failure, and the order of events.
public protocol RepositoryLocking: Sendable {
    /// Waits until no other run holds the lock of the repository `folder` is in, then holds it.
    /// `command` is what will run, for the holder record other waiters read.
    func acquire(repositoryOf folder: URL, command: String) async throws -> any RepositoryHold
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

    public func acquire(repositoryOf folder: URL, command: String) async throws -> any RepositoryHold {
        let root = try await SharedBrowser.repositoryRoot(of: folder.path, runner: runner, git: git)
        // No inherited holder: nothing linkC verifies is part of someone else's run.
        return try await RepositoryLock.acquire(
            root: root, command: "linkC verification: \(command)", in: directory, environment: [:],
            onWait: { waiting in
                switch waiting {
                case .holder(let holder):
                    NSLog("[linkC verify] waiting for %d (%@) in %@", holder.pid, holder.command, root)
                case .unrecorded:
                    NSLog("[linkC verify] waiting for another run in %@", root)
                }
            })
    }
}
