import Foundation

public enum TerminalFiling {
    /// The project a terminal belongs to: its filing first; otherwise the project whose folder is
    /// exactly the terminal's folder; otherwise nil. A subfolder is its own folder, not part of its
    /// parent project. Paths compare standardized, as the rest of the sidebar compares them.
    public static func project(forTerminal id: String, cwd: String, filed: [String: String], projects: Set<String>) -> String? {
        if let explicit = filed[id] {
            return ProjectPath.canonical(explicit)
        }
        let canonicalCwd = ProjectPath.canonical(cwd)
        return projects.map { ProjectPath.canonical($0) }.first { $0 == canonicalCwd }
    }

    /// The folder whose rows in the project tree a terminal is among: its project, or the worktree whose top folder it
    /// is in while that worktree's repo shows there (`projects`, by the folders sessions and filed terminals are in).
    public static func treeFolder(forTerminal id: String, cwd: String, filed: [String: String], projects: Set<String>,
                                  worktrees: [String: WorktreePlace]) -> String? {
        if let project = project(forTerminal: id, cwd: cwd, filed: filed, projects: projects) { return project }
        let folder = ProjectPath.canonical(cwd)
        guard let place = worktrees[folder], place.top == folder,
              projects.contains(where: { (worktrees[$0]?.repo ?? $0) == place.repo }) else { return nil }
        return folder
    }

    /// The project a session's row and tab sit under: its folder. An adopted session stands for a terminal, so
    /// it keeps the project that terminal was filed under, as the terminal's own row did.
    public static func project(forSession session: Session, filed: [String: String]) -> String {
        guard session.adoptedTerminal, let explicit = filed[session.id] else { return session.cwd }
        return ProjectPath.canonical(explicit)
    }
}
