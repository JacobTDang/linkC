import Foundation

/// A project row's state dot: coral when any session, or agent in one of its terminals, wants you, teal
/// when any is working or has a running subagent, none when everything is idle.
public enum ProjectDot: Equatable, Sendable {
    case none, working, attention
}

/// One session nested under its project in the sidebar.
public struct SidebarSessionRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let agentKind: AgentKind
    public let title: String
    public let status: SessionRowStatus
    public let state: SessionState
    /// The row stands for a terminal the user started the agent in: closing it closes that terminal.
    public let adopted: Bool
    /// The project the row sits under when that is not its folder's: the user filed its terminal there, and
    /// moving it out puts it back. nil for a row at home.
    public let filedUnder: String?
    /// What the session is for, which its row carries as a tag.
    public let role: SessionRole?
    /// The user's own label, which they can take off. nil when `role` is what linkC started the session as.
    public let label: SessionRole?

    public init(
        id: String, agentKind: AgentKind, title: String, status: SessionRowStatus, state: SessionState = .ready,
        adopted: Bool = false, filedUnder: String? = nil, role: SessionRole? = nil,
        label: SessionRole? = nil
    ) {
        self.id = id
        self.agentKind = agentKind
        self.title = title
        self.status = status
        self.state = state
        self.adopted = adopted
        self.filedUnder = filedUnder
        self.role = role
        self.label = label
    }
}

/// A git worktree in its repo's project: the sessions and terminals in that folder.
public struct SidebarWorktree: Identifiable, Equatable, Sendable {
    public var id: String { path }
    /// The folder they work in, whose inbox, mods and menu they keep.
    public let path: String
    public let name: String
    public let sessions: [SidebarSessionRow]
    public let terminals: [ShellRow]

    /// The sessions linkC started: the terminals the user started agents in are theirs to close.
    public var launchedSessions: [String] { sessions.filter { !$0.adopted }.map(\.id) }
}

/// One project row: a folder with at least one live session, or with at least one terminal filed
/// under it, or the repo of a worktree that has one.
public struct SidebarProject: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let dot: ProjectDot
    public let isExpanded: Bool
    /// The rows in the project's own folder.
    public let sessions: [SidebarSessionRow]
    public let terminals: [ShellRow]
    /// Its worktrees with a row, listed after them.
    public let worktrees: [SidebarWorktree]

    /// The sessions and terminals the project lists while open, and hides while collapsed.
    public var rowCount: Int { allSessions.count + allTerminals.count }

    /// How many of those want you.
    public var wantsYou: Int {
        allSessions.count { $0.status.tone == .attention } + allTerminals.count { TUIGlyph.terminal($0) == .needsYou }
    }

    /// The sessions linkC started, in its worktrees too: the terminals the user started agents in are theirs to close.
    public var launchedSessions: [String] {
        sessions.filter { !$0.adopted }.map(\.id) + worktrees.flatMap(\.launchedSessions)
    }

    /// Its rows from top to bottom: its own sessions and terminals, then each worktree's.
    public var rowIDs: [String] {
        sessions.map(\.id) + terminals.map(\.id) + worktrees.flatMap { $0.sessions.map(\.id) + $0.terminals.map(\.id) }
    }

    private var allSessions: [SidebarSessionRow] { sessions + worktrees.flatMap(\.sessions) }
    private var allTerminals: [ShellRow] { terminals + worktrees.flatMap(\.terminals) }
}

/// Builds the sidebar's Projects section from live sessions. Pure: every input is a value.
public enum SidebarModel {
    public struct Input: Equatable, Sendable {
        public let session: Session
        public let title: String
        public let status: SessionRowStatus

        public init(session: Session, title: String, status: SessionRowStatus) {
            self.session = session
            self.title = title
            self.status = status
        }
    }

    /// Projects in `order` (the order they were first opened); a project not in `order` goes after
    /// them in encounter order. Sessions stay in `inputs` order (opened order). Each of `shells` is
    /// filed under its project (`TerminalFiling.project`, using `filed`) or, with none, returned in
    /// `unfiled` instead. A project with no live session still shows as long as a live terminal is
    /// filed under it. A project is open when `expandOverrides` says so; with no override it is open
    /// only while it holds the selected session or terminal, so moving into a project opens it and
    /// collapsing it afterwards sticks. `labels` are the roles the user gave sessions, by id.
    /// A folder in `worktrees` is listed inside its repo's project, which shows even with no row of its own; a repo
    /// not in `order` takes the first place one of its worktrees has there.
    public static func projects(
        inputs: [Input], shells: [ShellRow] = [], filed: [String: String] = [:], order: [String], expandOverrides: [String: Bool], selectedId: String?,
        labels: [String: SessionRole] = [:], worktrees: [String: WorktreePlace] = [:]
    ) -> (projects: [SidebarProject], unfiled: [ShellRow]) {
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })

        var folders: [String] = []
        var seenPaths: Set<String> = []

        // An adopted session is listed under the project its terminal was filed under, else under its folder.
        let pathOf: (Input) -> String = { TerminalFiling.project(forSession: $0.session, filed: filed) }
        for input in inputs {
            let path = pathOf(input)
            if seenPaths.insert(path).inserted {
                folders.append(path)
            }
        }
        // Every filed terminal's project first, in launch order, so a terminal whose folder only a
        // later terminal's filing makes a project still lists under it.
        for shell in shells {
            if let p = filed[shell.id].map(ProjectPath.canonical), seenPaths.insert(p).inserted {
                folders.append(p)
            }
        }
        var projectTerminals: [String: [ShellRow]] = [:]
        var unfiled: [ShellRow] = []

        for shell in shells {
            if let p = TerminalFiling.treeFolder(
                forTerminal: shell.id, cwd: shell.cwd, filed: filed, projects: seenPaths, worktrees: worktrees) {
                projectTerminals[p, default: []].append(shell)
                if seenPaths.insert(p).inserted { folders.append(p) }
            } else {
                unfiled.append(shell)
            }
        }

        var projectPaths: [String] = []
        var foldersIn: [String: [String]] = [:]
        for folder in folders {
            let project = worktrees[folder]?.repo ?? folder
            if foldersIn[project] == nil { projectPaths.append(project) }
            foldersIn[project, default: []].append(folder)
        }
        let place: (Int, String) -> Int = { offset, project in
            rank[project] ?? foldersIn[project]?.compactMap { rank[$0] }.min() ?? order.count + offset
        }
        let sorted = projectPaths.enumerated().sorted { place($0.offset, $0.element) < place($1.offset, $1.element) }.map(\.element)

        let sessionRows: (String) -> [SidebarSessionRow] = { folder in
            inputs.filter { pathOf($0) == folder }.map {
                SidebarSessionRow(
                    id: $0.session.id, agentKind: $0.session.agentKind, title: $0.title, status: $0.status,
                    state: $0.session.state, adopted: $0.session.adoptedTerminal,
                    filedUnder: folder == $0.session.cwd ? nil : folder,
                    role: SessionRole.of($0.session, label: labels[$0.session.id]), label: labels[$0.session.id])
            }
        }

        let projectsList = sorted.map { path -> SidebarProject in
            let within = foldersIn[path] ?? []
            let rows = inputs.filter { within.contains(pathOf($0)) }
            let terms = within.flatMap { projectTerminals[$0] ?? [] }
            let holdsSelection = rows.contains { $0.session.id == selectedId } || terms.contains { $0.id == selectedId }
            // A terminal's title is the shell's, so only a session linkC launched can name its project.
            let launched = rows.filter { pathOf($0) == path }.map(\.session).filter { !$0.adoptedTerminal }
            let name = launched.isEmpty
                ? URL(fileURLWithPath: path).lastPathComponent
                : ProjectGroup(workspacePath: path, sessions: launched).title

            return SidebarProject(
                path: path,
                name: name,
                dot: dot(for: rows, terminals: terms),
                isExpanded: expandOverrides[path] ?? holdsSelection,
                sessions: sessionRows(path),
                terminals: projectTerminals[path] ?? [],
                worktrees: within.filter { $0 != path }.map { folder in
                    SidebarWorktree(
                        path: folder, name: worktrees[folder]?.name(of: folder) ?? URL(fileURLWithPath: folder).lastPathComponent,
                        sessions: sessionRows(folder), terminals: projectTerminals[folder] ?? [])
                }
            )
        }

        return (projects: projectsList, unfiled: unfiled)
    }

    static func dot(for rows: [Input], terminals: [ShellRow] = []) -> ProjectDot {
        let dots = rows.map { dot(status: $0.status) } + terminals.map { dot(terminal: $0) }
        if dots.contains(.attention) { return .attention }
        return dots.contains(.working) ? .working : .none
    }

    /// A terminal's dot: its agent's, coral while it waits on you, teal while it works.
    public static func dot(terminal: ShellRow) -> ProjectDot {
        switch TUIGlyph.terminal(terminal) {
        case .needsYou: return .attention
        case .working: return .working
        default: return .none
        }
    }

    /// One session's dot, by the rule a project's dot is built from: coral when it wants you, teal
    /// when its row says it works (its own turn, or the subagents it runs), none when idle.
    public static func dot(status: SessionRowStatus) -> ProjectDot {
        if status.isCoral { return .attention }
        return status.tone == .working ? .working : .none
    }
}
