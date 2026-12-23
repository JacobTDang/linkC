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

/// One project row: a folder with at least one live session, or with at least one terminal filed
/// under it.
public struct SidebarProject: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let dot: ProjectDot
    public let isExpanded: Bool
    public let sessions: [SidebarSessionRow]
    public let terminals: [ShellRow]

    /// The rows the project lists while open, and hides while collapsed.
    public var rowCount: Int { sessions.count + terminals.count }

    /// Whether any session was started by linkC: the terminals the user started agents in are theirs to close.
    public var hasLaunchedSessions: Bool { sessions.contains { !$0.adopted } }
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
    public static func projects(
        inputs: [Input], shells: [ShellRow] = [], filed: [String: String] = [:], order: [String], expandOverrides: [String: Bool], selectedId: String?,
        labels: [String: SessionRole] = [:]
    ) -> (projects: [SidebarProject], unfiled: [ShellRow]) {
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })

        var projectPathsList: [String] = []
        var seenPaths: Set<String> = []

        // An adopted session is listed under the project its terminal was filed under, else under its folder.
        let pathOf: (Input) -> String = { TerminalFiling.project(forSession: $0.session, filed: filed) }
        for input in inputs {
            let path = pathOf(input)
            if seenPaths.insert(path).inserted {
                projectPathsList.append(path)
            }
        }
        // Every filed terminal's project first, in launch order, so a terminal whose folder only a
        // later terminal's filing makes a project still lists under it.
        for shell in shells {
            if let p = filed[shell.id].map(ProjectPath.canonical), seenPaths.insert(p).inserted {
                projectPathsList.append(p)
            }
        }
        var projectTerminals: [String: [ShellRow]] = [:]
        var unfiled: [ShellRow] = []

        for shell in shells {
            if let p = TerminalFiling.project(forTerminal: shell.id, cwd: shell.cwd, filed: filed, projects: seenPaths) {
                projectTerminals[p, default: []].append(shell)
            } else {
                unfiled.append(shell)
            }
        }

        let sorted = projectPathsList.enumerated().sorted { a, b in
            (rank[a.element] ?? order.count + a.offset)
                < (rank[b.element] ?? order.count + b.offset)
        }.map(\.element)

        let projectsList = sorted.map { path -> SidebarProject in
            let rows = inputs.filter { pathOf($0) == path }
            let terms = projectTerminals[path] ?? []
            let holdsSelection = rows.contains { $0.session.id == selectedId } || terms.contains { $0.id == selectedId }
            // A terminal's title is the shell's, so only a session linkC launched can name its project.
            let launched = rows.map(\.session).filter { !$0.adoptedTerminal }
            let name = launched.isEmpty
                ? URL(fileURLWithPath: path).lastPathComponent
                : ProjectGroup(workspacePath: path, sessions: launched).title

            return SidebarProject(
                path: path,
                name: name,
                dot: dot(for: rows, terminals: terms),
                isExpanded: expandOverrides[path] ?? holdsSelection,
                sessions: rows.map {
                    SidebarSessionRow(
                        id: $0.session.id, agentKind: $0.session.agentKind, title: $0.title, status: $0.status,
                        state: $0.session.state, adopted: $0.session.adoptedTerminal,
                        filedUnder: path == $0.session.cwd ? nil : path,
                        role: SessionRole.of($0.session, label: labels[$0.session.id]), label: labels[$0.session.id])
                },
                terminals: terms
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
