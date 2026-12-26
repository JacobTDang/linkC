import AppKit
import LinkCKit

/// The sidebar's live inputs. Reads only — the writers are `sampleSidebar()` (once a second while
/// the panel is visible or a torn-off window is open, from the coordinator's sweep, and once as the panel
/// opens) and `markOnScreenSeen()` (just before the selection, the open screen, what a window shows, or the
/// panel's visibility changes) — never a view body.
extension AppModel {
    /// The session whose terminal is actually on screen: selected, no screen layered over it,
    /// panel visible. While a split shows, only a selected pane counts: after a pane ends, the
    /// manager's fallback selection sits behind the grid until `repairSplitSelection()` moves off it.
    /// A selection that lives in a torn-off window is not in the panel: the panel shows a note there.
    var onScreenSessionId: String? {
        guard panelVisible, activeScreen == nil, let id = selectedId else { return nil }
        if let splitProject, !(sidebarState.split(for: splitProject)?.members.contains(id) ?? false) { return nil }
        if host(of: id) != nil { return nil }
        return id
    }

    /// Whether the left column can fold away beside the center: only the tab row draws the `»` that brings
    /// it back, and the tab row shows only when no screen is open and a project is. On a screen or the
    /// launcher the tree stays, and the saved fold is left as it was. The column's `«` and the panel's layout
    /// both read this, so the button is drawn exactly where it works.
    var leftColumnCanFold: Bool {
        activeScreen == nil && currentProject != nil
    }

    /// Whether the tree highlights the row for terminal `id`: it is the selection, and the Board or an app
    /// tab is not covering it. The session rows and the terminal rows share this one answer.
    func treeRowIsSelected(_ id: String) -> Bool {
        id == selectedId && boardProject == nil && appTab == nil && modTab == nil && browserProject == nil
    }

    /// Every live session's row title, keyed by session id.
    var sessionTitles: [String: String] {
        SessionTitles.resolve(
            sessions: sessions,
            claudeTitle: { usage.sessionTitle($0) },
            heldTask: { heldTask(for: $0) }
        )
    }

    /// The task a session is holding, read from its project's inbox file — which no observation
    /// sees change, so `sampleSidebar()` watches it for the sidebar.
    private func heldTask(for session: Session) -> TaskRecord? {
        inbox(for: session.cwd).flatMap { SessionTitles.heldTask(for: session, in: $0.tasks) }
    }

    func rowStatus(_ session: Session, now: Date = Date()) -> SessionRowStatus {
        let limited = session.state == .error && agentLimit(for: session) != nil
        return attention.status(
            for: session,
            onScreen: session.id == onScreenSessionId,
            rateLimited: limited,
            limitedWork: limited ? limitedWork(of: session) : nil,
            subagents: usage.runningSubagents(session.id, now: now),
            now: now
        )
    }

    /// What the open session's header says of the usage limit that stopped it. Opening it cleared its row's error.
    func limitNote(_ session: Session) -> String? {
        guard session.state == .error || coordinator?.wasStoppedAtLimit(session.id) == true, agentLimit(for: session) != nil else { return nil }
        return LimitedWork.label(limitedWork(of: session))
    }

    private func limitedWork(of session: Session) -> String? {
        inbox(for: session.cwd).flatMap { inbox in
            LimitedWork.words(for: session.id, agent: session.agentKind, in: inbox) { id in
                sessions.first { $0.id == id }.flatMap { coordinator?.role(of: $0) }
            }
        }
    }

    /// The session's current action ("$ swift test", "Thinking…", etc.) while it's working,
    /// and while it's blocked on a permission prompt. Idle sessions never state an absence.
    func currentActivity(_ session: Session) -> String? {
        if let hookActivity = usage.sessionActivity(session.id), !hookActivity.isEmpty {
            return hookActivity
        }
        if let term = coordinator?.terminals.session(id: session.id),
           let liveActivity = term.liveActivityLine(), !liveActivity.isEmpty {
            return liveActivity
        }
        if session.agentKind == .claude, session.state.bucket == .active {
            return "Thinking…"
        }
        if session.state == .waitingPermission {
            return "Permission required"
        }
        return nil
    }

    /// The sidebar's Projects rows and the terminals that belong to none of them — built once from
    /// the same inputs, so a caller needing both never builds the model twice. Called from the
    /// sidebar's body: the observable state it reads re-renders the sidebar the moment it changes,
    /// and `sidebarSignal` covers the inputs that are not observable.
    func sidebarSections(now: Date = Date()) -> (projects: [SidebarProject], unfiled: [ShellRow]) {
        let titles = sessionTitles
        let inputs = sessions.map { session in
            SidebarModel.Input(
                session: session,
                title: titles[session.id] ?? session.agentKind.shortName,
                status: rowStatus(session, now: now)
            )
        }
        return SidebarModel.projects(
            inputs: inputs,
            shells: visibleShellRows,
            filed: sidebarState.terminalProjects,
            order: sidebarState.projectOrder,
            expandOverrides: sidebarState.expandOverrides,
            selectedId: selectedId,
            labels: sidebarState.labels,
            worktrees: worktrees
        )
    }

    /// The ids of the tree's rows, top to bottom, those of collapsed projects too.
    var treeRowIDs: [String] {
        let tree = sidebarSections()
        return tree.projects.flatMap(\.rowIDs) + tree.unfiled.map(\.id)
    }

    /// The folders in git worktrees, whose rows the tree lists under their repo's project.
    private var worktrees: [String: WorktreePlace] {
        WorktreePlace.known(remembered: sidebarState.worktrees, roots: repoRoots.roots, sessions: sessions)
    }

    /// The project whose group in the tree holds `session`'s row: its repo's, for one in a worktree.
    private func treeProject(of session: Session, _ worktrees: [String: WorktreePlace]) -> String {
        let folder = projectPath(of: session)
        return worktrees[folder]?.repo ?? folder
    }

    /// The same for a terminal; nil for one no project holds.
    private func treeProject(of shell: ShellRow, _ worktrees: [String: WorktreePlace], projects: Set<String>) -> String? {
        TerminalFiling.treeFolder(
            forTerminal: shell.id, cwd: shell.cwd, filed: sidebarState.terminalProjects, projects: projects, worktrees: worktrees
        ).map { worktrees[$0]?.repo ?? $0 }
    }

    /// Every known project's folder, standardized: live sessions', plus any project that holds a
    /// live filed terminal. A worktree is one, though its rows show under its repo's project.
    /// Lets a terminal's project be resolved (`TerminalFiling.project`) without building the model.
    var knownProjectPaths: Set<String> {
        Set(sessions.map(projectPath(of:)))
            .union(visibleShellRows.compactMap { sidebarState.terminalProjects[$0.id] })
    }

    /// What the sessions' rows say, counted: how many work, wait on the user, or are coral.
    private var sessionCounts: SessionCounts {
        SessionCounts(sessions.map { rowStatus($0) })
    }

    /// Agents started in terminals, by the glyph they draw.
    private var terminalAgentGlyphs: [TUIStatus] {
        visibleShellRows.filter { $0.runningAgent != nil }.map(TUIGlyph.terminal)
    }

    /// Sessions, and agents started in terminals, that want the user — drives the menu-bar tint.
    var attentionCount: Int {
        sessionCounts.coral + terminalAgentGlyphs.count { $0 == .needsYou }
    }

    /// Sessions, and agents started in terminals, waiting on the user, errors excluded: the hint bar's "needs you".
    var needsYouCount: Int {
        sessionCounts.needsYou + terminalAgentGlyphs.count { $0 == .needsYou }
    }

    /// Sessions at work, whether their own turn works or subagents they started still run, and agents at work
    /// in terminals: the hint bar's "working".
    var workingCount: Int {
        sessionCounts.working + terminalAgentGlyphs.count { $0 == .working }
    }

    /// Once a second while the panel is visible or a torn-off window is open (`syncSweepVisibility()`),
    /// and once as the panel opens: keep a showing split's selection on its panes, forget ended
    /// sessions, put away cards that are out of date, drop split members that are gone, mark what is on
    /// screen as seen, keep the project order, expand projects that just turned coral, and publish the
    /// sidebar's non-observable inputs.
    /// The sidebar re-renders on the publish only when one of them changed — a quiet second
    /// re-renders nothing.
    func sampleSidebar() {
        let now = Date()
        repairSplitSelection()
        attention.retain(only: Set(sessions.map(\.id) + shellRows.map(\.id)))
        markOnScreenSeen(at: now)
        cornerAlerts.keepCurrent(Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.state) }))
        pruneSplits()
        pruneTornOff()
        // Filed paths are canonical already: `SidebarState` canonicalizes them as it files them.
        let filedPaths = Set(sidebarState.terminalProjects.values).sorted()
        sidebarState.noteProjects(sessions.map(projectPath(of:)) + filedPaths)
        let projects = knownProjectPaths
        let worktrees = worktrees
        let selectedProject: String?
        if let session = sessions.first(where: { $0.id == selectedId }) {
            selectedProject = treeProject(of: session, worktrees)
        } else if let shell = shellRows.first(where: { $0.id == selectedId }) {
            selectedProject = treeProject(of: shell, worktrees, projects: projects)
        } else {
            selectedProject = nil
        }
        sidebarState.noteSelectedProject(selectedProject)
        sidebarSignal.publish(SidebarSignal(
            sessions: sessions,
            heldTitle: { heldTask(for: $0).map(SessionTitles.taskTitle) },
            isRateLimited: { agentLimit(for: $0) != nil },
            contextPercent: { [coordinator] in coordinator?.contextPercent(ofSession: $0.id) }))
        // A project is coral while any of its sessions, or an agent in a terminal filed under it, is: the same
        // test its row's dot uses.
        let coralTerminals = visibleShellRows.filter { SidebarModel.dot(terminal: $0) == .attention }.compactMap {
            treeProject(of: $0, worktrees, projects: projects)
        }
        let coralSessions = sessions.filter { rowStatus($0, now: now).isCoral }.map { treeProject(of: $0, worktrees) }
        sidebarState.noteCoral(Set(coralSessions + coralTerminals))
    }

    /// A split holds its project's live terminals: a member that ended or was stopped drops out, so the
    /// cap and the drop positions match the grid shown, and fewer than two left is no split. Safe across
    /// a relaunch: the sessions and shells linkC relaunches at start-up keep their ids and are live by the
    /// time both coordinators exist, so the guard below keeps the first prune from seeing them as gone.
    /// Without a coordinator and shell coordinator (start-up failed) nothing is live, so nothing can be
    /// judged gone: the saved splits are left alone.
    private func pruneSplits() {
        guard coordinator != nil, shells != nil else { return }
        for project in sidebarState.projectsWithSplits {
            guard let split = sidebarState.split(for: project) else { continue }
            let pruned = split.pruned(keeping: splittableIDs(in: project), modTabsKnown: modTabsKnown)
            let gone = split.members.filter { !pruned.members.contains($0) }
            if !gone.isEmpty {
                NSLog("[linkC] split for %@ dropped terminals or mod tabs no longer live there: %@", project, gone.joined(separator: ", "))
            }
            if !pruned.isViable {
                sidebarState.clearSplit(for: project)
            } else if pruned != split {
                sidebarState.setSplit(pruned, for: project)
            }
        }
    }

    /// A torn-off window stays open only while what it shows is live: a terminal that ended closes its
    /// window, and so does a split with fewer than two live terminals left. Same guard as `pruneSplits()`:
    /// without both coordinators nothing is live, so nothing can be judged gone. Each window closed is
    /// logged, and the saved state is written only when one did.
    func pruneTornOff() {
        guard coordinator != nil, shells != nil, !tornOff.isEmpty else { return }
        // Only the splits in a window are judged: each costs a filesystem call per live terminal list.
        let splitWindows = tornOff.windows.compactMap { window -> String? in
            if case .split(let project) = window.item { project } else { nil }
        }
        let activeSplits = Set(splitWindows.filter(splitIsActive))
        // A browser whose repository is not known yet is not judged: it is still being looked up.
        let openBrowsers = Set(tornOff.windows.compactMap { window -> String? in
            guard case .browser(let project) = window.item,
                  browsers.root(of: project) == nil || browsers.isAdded(in: project) else { return nil }
            return project
        })
        let result = tornOff.pruned(liveTerminals: liveTerminalIDs, activeSplits: activeSplits, openBrowsers: openBrowsers)
        guard !result.closed.isEmpty else { return }
        for item in result.closed {
            switch item {
            case .terminal(let id): NSLog("[linkC] window closed: its terminal %@ is no longer live", id)
            case .split(let project): NSLog("[linkC] window closed: the split for %@ has fewer than two live terminals", project)
            case .browser(let project): NSLog("[linkC] window closed: the browser for %@ was closed", project)
            }
        }
        sidebarState.setTornOff(result.kept)
        syncSweepVisibility()
    }

    /// Mark the on-screen session seen, and the one in the key torn-off window while linkC is the
    /// active app. Runs with `sampleSidebar()`, and just before the selection, the open screen, what a
    /// window shows (its focused pane, its split, its existence), or the panel's visibility changes, so a
    /// turn that finished while the user watched never reads as unseen afterwards.
    func markOnScreenSeen(at now: Date = Date()) {
        markSeen(onScreenSessionId, at: now)
        if NSApp.isActive { markSeen(keyWindowSessionId, at: now) }
    }

    /// Marks session `id` seen; nil or an id that isn't a session does nothing.
    func markSeen(_ id: String?, at now: Date) {
        guard let id, let session = sessions.first(where: { $0.id == id }) else { return }
        attention.markSeen(session, at: now)
    }

    /// Checks if a session's agent has an active rate limit recorded in the inbox.
    /// An agy agent can carry one limit per quota pool: the live one that ends last is the one shown.
    func agentLimit(for session: Session) -> AgentLimitStatus? {
        inbox(for: session.cwd)?.liveLimit(for: session.agentKind, now: Date())
    }

    /// Every agent's most recent live cap across the workspaces that have a session. When an agent
    /// is capped in more than one, the furthest-out cooldown wins: that is when it can work again.
    var agentLimits: [AgentKind: AgentLimitStatus] {
        AgentLimitsCache.limits(for: Set(sessions.map(\.cwd))) { [weak self] path in
            self?.inbox(for: path)
        }
    }

    /// The left column's attention list: every live session, and agent started in a terminal, that wants
    /// you and that you have not looked at since it began, needs you first.
    func attentionItems(now: Date = Date()) -> [AttentionItem] {
        let titles = sessionTitles
        let projects = knownProjectPaths
        let worktrees = worktrees
        let terminals = visibleShellRows.compactMap { row in
            // The project it is filed under, wherever its shell has `cd`'d to, as the tree files it.
            let project = treeProject(of: row, worktrees, projects: projects) ?? row.cwd
            return AttentionList.Input(terminal: row, project: URL(fileURLWithPath: project).lastPathComponent)
        }
        return AttentionList.build(terminals + sessions.map { session in
            let limit = session.state == .error ? agentLimit(for: session) : nil
            return AttentionList.Input(
                id: session.id,
                title: titles[session.id] ?? session.agentKind.shortName,
                project: URL(fileURLWithPath: treeProject(of: session, worktrees)).lastPathComponent,
                state: session.state,
                tone: rowStatus(session, now: now).tone,
                limitRetry: limit.map { "retry \(AgeFormat.compact(from: now, to: $0.cooldownExpiresAt))" },
                since: session.stateChangedAt)
        }, lastSeen: attention.lastSeen)
    }

    /// A click on an attention item: opens it and takes it off the list until its state changes again.
    func openAttentionItem(_ id: String, now: Date = Date()) {
        focus(id)
        if let session = sessions.first(where: { $0.id == id }) {
            attention.markSeen(session, at: now)
        } else if let since = shellRows.first(where: { $0.id == id })?.agentActivity?.since {
            attention.markSeen(id: id, since: since, at: now)
        }
    }

    /// Live sessions, counted at the top of the left column.
    var liveSessionCount: Int { sessions.count { $0.state != .ended } }

    /// The inspector's usage block: a row per agent with something to show — its windows, a cap linkC
    /// watched, or a failed read. An agent with none of those has no row.
    func usageRows(now: Date = Date()) -> [UsageRow] {
        UsageRows.build(claude: coordinator?.claudeUsage, codex: codexUsage, agy: askedUsage[.agy],
                        dsh: askedUsage[.dsh], limits: agentLimits,
                        isEnabled: preferences.agentModels.isEnabled, now: now)
    }
}

/// In-memory cache for workspace agent limits to prevent repetitive synchronous disk reads
/// on the main actor when `TimelineView` evaluates `usageRows` every 30s.
@MainActor
enum AgentLimitsCache {
    private static var cached: [AgentKind: AgentLimitStatus] = [:]
    private static var lastFetched: Date = .distantPast
    private static var lastPaths: Set<String> = []
    private static let ttl: TimeInterval = 60.0

    static func limits(
        for paths: Set<String>,
        now: Date = Date(),
        fetchInbox: (String) -> Inbox?
    ) -> [AgentKind: AgentLimitStatus] {
        if paths == lastPaths, now.timeIntervalSince(lastFetched) < ttl {
            return cached
        }
        var latest: [AgentKind: AgentLimitStatus] = [:]
        for path in paths {
            for limit in fetchInbox(path)?.agentLimits ?? [] {
                if let existing = latest[limit.agent], existing.cooldownExpiresAt >= limit.cooldownExpiresAt {
                    continue
                }
                latest[limit.agent] = limit
            }
        }
        cached = latest
        lastFetched = now
        lastPaths = paths
        return latest
    }
}
