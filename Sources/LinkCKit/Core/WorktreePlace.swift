import Foundation

/// Where a folder in a linked git worktree is shown: under the project of its repo's main checkout. It says nothing
/// about where a session there works: its inbox, tabs, mods and browser are its own folder's.
public struct WorktreePlace: Codable, Equatable, Sendable {
    /// The repo's main checkout.
    public let repo: String
    /// The worktree's own top folder.
    public let top: String

    public init(repo: String, top: String) {
        self.repo = repo
        self.top = top
    }

    /// What the tree calls `folder`: the worktree's name, then the path inside it for a folder deeper in.
    public func name(of folder: String) -> String {
        let name = URL(fileURLWithPath: top).lastPathComponent
        return folder.hasPrefix(top + "/") ? name + folder.dropFirst(top.count) : name
    }

    /// The place of every folder known to be in a worktree: git's answer (`roots`), else what git said last
    /// (`remembered`), else the project linkC made a worker's worktree for. So a row does not jump between groups
    /// while git has not answered. For showing only: `AutoAccept` goes by git's answer alone.
    public static func known(remembered: [String: WorktreePlace], roots: [String: RepoRoots.Root],
                             sessions: [Session]) -> [String: WorktreePlace] {
        var known = remembered
        for session in sessions where known[session.cwd] == nil {
            guard let home = session.origin?.homeProject else { continue }
            known[session.cwd] = WorktreePlace(repo: ProjectPath.canonical(home), top: session.cwd)
        }
        for (folder, root) in roots {
            if case .repo = root { known[folder] = root.place }
        }
        return known
    }
}

/// Which sessions a project's auto-accept covers.
public enum AutoAccept {
    /// Whether linkC accepts permission prompts for `session`: when `isOn` for the project it is listed in, or for the
    /// repo git says its folder is a worktree of. While git has not named that repo (`root` nil or failed) the prompt
    /// stays with the user.
    public static func covers(_ session: Session, listedIn project: String, root: RepoRoots.Root?, isOn: (String) -> Bool) -> Bool {
        if isOn(project) { return true }
        guard !session.adoptedTerminal, let repo = root?.place?.repo else { return false }
        return isOn(repo)
    }
}
