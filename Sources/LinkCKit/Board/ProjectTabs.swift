import Foundation

/// One tab in a project's strip: its Board, its Split, one of its agent sessions, one of its terminals, or an app.
public struct ProjectTab: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case board
        case agent(AgentKind)
        case terminal
        case app
        /// A tab a mod added with `$.tab.add`.
        case mod
        case split
        /// The repository's browser, added from the `+` menu.
        case browser
    }

    public let id: String
    public let kind: Kind
    public let title: String
    /// At work, in its own turn or through subagents it started: closing it asks first.
    public let isWorking: Bool
    /// A session of an agent the user started in a terminal of their own: closing it closes that terminal.
    public let adopted: Bool

    public init(id: String, kind: Kind, title: String, isWorking: Bool, adopted: Bool = false) {
        self.id = id
        self.kind = kind
        self.title = title
        self.isWorking = isWorking
        self.adopted = adopted
    }

    /// What the tab's close button says it does.
    public var closeHelp: String {
        if kind == .board { return "Close the Board" }
        if kind == .split { return "Close the split" }
        if kind == .browser { return "Close the browser" }
        return adopted ? "Close this terminal" : "Stop this session"
    }

    /// What dragging this tab's chip carries: a terminal, a mod tab or the Browser carries its id the way
    /// a terminal does, so it drops on a terminal's edge to split with it; the Split carries its own type,
    /// which nothing accepts, so only dragging it out does anything. nil for the Board and apps.
    public var drag: TabDrag? {
        switch kind {
        case .agent, .terminal, .mod, .browser, .app: .terminal(id)
        case .split: .split(id)
        case .board: nil
        }
    }
}

/// What a tab chip's drag carries.
public enum TabDrag: Equatable, Sendable {
    /// A tab's id, as a terminal's chip carries it: split edges, the strip and the sidebar accept it.
    case terminal(String)
    /// A Split chip's id, under a type of its own.
    case split(String)
}

/// A project's tabs and how keys move between them. Pure: sessions and terminals come in as values.
public enum ProjectTabs {
    public static func standardized(_ path: String) -> String {
        ProjectPath.canonical(path)
    }

    public static func boardID(_ path: String) -> String {
        boardID(canonical: standardized(path))
    }

    /// The Board tab's id for a path that is already canonical — no filesystem lookup.
    public static func boardID(canonical path: String) -> String {
        "board:" + path
    }

    /// The Split tab's id for a canonical project path.
    public static func splitID(canonical path: String) -> String {
        "split:" + path
    }

    public static func appTabID(project: String, folder: String) -> String {
        "app:" + standardized(project) + "#" + standardized(folder)
    }

    /// A mod tab's id: the surface's own id, which names the mod and the tab.
    public static func modTabID(surfaceID: String) -> String {
        "mod:" + surfaceID
    }

    /// The Browser tab's id for a canonical project path.
    public static func browserID(canonical path: String) -> String {
        "browser:" + path
    }

    /// The project whose Browser tab `id` is; nil for any other tab.
    public static func browserProject(_ id: String) -> String? {
        id.hasPrefix("browser:") ? String(id.dropFirst("browser:".count)) : nil
    }

    public static func isBrowserTab(_ id: String) -> Bool {
        id.hasPrefix("browser:")
    }

    /// What `tab`, in canonical project `project`, opens in its own window: a session or terminal, the
    /// project's Split or its Browser. nil for the Board, apps and mod tabs, which have no window of their own.
    public static func windowItem(for tab: ProjectTab, in project: String) -> TornOffItem? {
        switch tab.kind {
        case .agent, .terminal: .terminal(tab.id)
        case .split: .split(project)
        case .browser: .browser(project)
        case .board, .app, .mod: nil
        }
    }

    /// The surface id a mod tab's id was made from; nil for any other tab.
    public static func modSurfaceID(fromTab id: String) -> String? {
        id.hasPrefix("mod:") ? String(id.dropFirst("mod:".count)) : nil
    }

    public static func isAppTab(_ id: String) -> Bool {
        id.hasPrefix("app:")
    }

    /// Whether `id` is a mod tab's id: a split member that draws a mod's surface, not a terminal.
    public static func isModTab(_ id: String) -> Bool {
        modSurfaceID(fromTab: id) != nil
    }

    /// The Board when it was added, then the Split when `split` holds two or more live members (terminals and mod tabs), then the project's agent sessions, then its terminals, then its open apps, then the tabs mods added — each in the order they were opened. `titles` holds live
    /// session titles, which win over the stored ones. `subagents` is how many a session runs now.
    ///
    /// - Precondition: Each `Session.cwd` is canonicalized upon creation (`Session.init`), so comparing
    ///   it with `folder` avoids per-session path normalization syscalls on every tab evaluation. An adopted
    ///   session whose terminal was filed under another project is that project's tab.
    public static func tabs(
        project path: String, sessions: [Session], shells: [ShellRow], filed: [String: String] = [:], titles: [String: String],
        openApps: [OpenApp] = [], modTabs: [(id: String, title: String)] = [], browser: Bool = false,
        split: ProjectSplit? = nil, boardAdded: Bool,
        subagents: (Session) -> Int = { _ in 0 }
    ) -> [ProjectTab] {
        let folder = standardized(path)
        var tabs: [ProjectTab] = []
        if boardAdded {
            tabs.append(ProjectTab(id: boardID(canonical: folder), kind: .board, title: "Board", isWorking: false))
        }
        for session in sessions where TerminalFiling.project(forSession: session, filed: filed) == folder {
            tabs.append(ProjectTab(
                id: session.id, kind: .agent(session.agentKind),
                title: titles[session.id] ?? session.title,
                isWorking: SessionWork.of(state: session.state, subagents: subagents(session)).isAtWork,
                adopted: session.adoptedTerminal))
        }
        for shell in shells {
            if TerminalFiling.project(forTerminal: shell.id, cwd: shell.cwd, filed: filed, projects: [folder]) == folder {
                tabs.append(ProjectTab(id: shell.id, kind: .terminal, title: shell.displayTitle, isWorking: shell.agentIsWorking))
            }
        }
        for app in openApps {
            tabs.append(ProjectTab(id: appTabID(project: folder, folder: app.folder), kind: .app, title: app.name, isWorking: false))
        }
        for tab in modTabs {
            tabs.append(ProjectTab(id: tab.id, kind: .mod, title: tab.title, isWorking: false))
        }
        if browser {
            tabs.append(ProjectTab(id: browserID(canonical: folder), kind: .browser, title: "Browser", isWorking: false))
        }
        if let split, split.isActive(liveIDs: Set(splittableIDs(tabs))) {
            let index = boardAdded ? 1 : 0
            tabs.insert(ProjectTab(id: splitID(canonical: folder), kind: .split, title: "Split", isWorking: false), at: index)
        }
        return tabs
    }

    /// The ids of `tabs` a project's split may hold, in strip order: its terminals and the tabs its mods drew.
    /// The Board, Split and app tabs are not.
    public static func splittableIDs(_ tabs: [ProjectTab]) -> [String] {
        tabs.compactMap { tab in
            switch tab.kind {
            case .agent, .terminal, .mod, .browser, .app: return tab.id
            case .board, .split: return nil
            }
        }
    }

    /// The ids of `tabs` that are terminals — the agent sessions and shell terminals — in strip order: the
    /// split members that can be the selection.
    public static func terminalIDs(_ tabs: [ProjectTab]) -> [String] {
        tabs.compactMap { tab in
            switch tab.kind {
            case .agent, .terminal: return tab.id
            case .board, .app, .mod, .split, .browser: return nil
            }
        }
    }

    /// The tab to show after the current one disappears: keep the user's prior tab when it still
    /// belongs to this project, otherwise use the first tab left in the project's strip.
    public static func fallback(in tabs: [ProjectTab], preferring id: String?) -> ProjectTab? {
        tabs.first { $0.id == id } ?? tabs.first
    }

    /// The tab to move to before the tab `closing` goes, so nothing outside the project is ever selected on the
    /// way: the tab `selected` when it is still one of the project's, otherwise the project's first remaining
    /// tab. `tabs` is the project's strip as it is now, the closing tab included. Nil when `closing` is the
    /// project's only tab.
    public static func replacement(afterClosing closing: String, in tabs: [ProjectTab], selected: String?) -> ProjectTab? {
        fallback(in: tabs.filter { $0.id != closing }, preferring: selected)
    }

    /// ⌘1–⌘9 pick the tabs in strip order.
    public static func tab(forDigit digit: Int, in tabs: [ProjectTab]) -> ProjectTab? {
        guard (1...9).contains(digit), digit <= tabs.count else { return nil }
        return tabs[digit - 1]
    }

    /// The next or previous tab, wrapping. An unknown current tab counts as the first tab.
    public static func cycle(from current: String?, in tabs: [ProjectTab], backwards: Bool) -> ProjectTab? {
        guard !tabs.isEmpty else { return nil }
        let index = tabs.firstIndex { $0.id == current } ?? 0
        let next = backwards ? (index - 1 + tabs.count) % tabs.count : (index + 1) % tabs.count
        return tabs[next]
    }
}
