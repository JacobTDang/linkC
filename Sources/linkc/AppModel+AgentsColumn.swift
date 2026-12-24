import LinkCKit
import Observation

extension AppModel {
    /// The agent cards of session `id`'s repo, for the inspector. Built from the list the coordinator
    /// publishes and the repos git already named: it reads, never asks.
    func agentsColumn(for id: String) -> AgentsColumn? {
        guard let coordinator, sessions.contains(where: { $0.id == id }) else { return nil }
        return AgentsColumn.build(projects: coordinator.knownProjects.projects, roots: repoRoots.roots, selectedId: id)
    }

    /// A click on session `id`'s card, among the cards beside session `beside`; `inWindow` says they are
    /// in a torn-off window. A card whose terminal is in the panel brings the panel up.
    func openAgentCard(_ id: String, beside: String, inWindow: Bool) {
        let window = host(of: id)
        switch AgentCardClick.of(card: id, besideSession: beside, inWindow: inWindow, cardInWindow: window != nil) {
        case .acknowledge:
            acknowledge(id)
        case .focus:
            focus(id)
        case .focusShowingPanel:
            focus(id)
            onShowPanel?()
        case .raiseWindow:
            if let window { raise(window, focusing: id) }
            acknowledge(id)
        }
    }

    /// Asks git for the repo of each folder a project, session or terminal is in that it has not named yet, and of
    /// those in `afresh` again. Part of the panel's sweep; git runs off the main thread, so the sweep does not wait
    /// for it.
    func resolveRepoRoots(afresh: Set<String> = []) {
        guard let coordinator else { return }
        let folders = coordinator.knownProjects.projects.map(\.path) + sessions.map(\.cwd)
            + visibleShellRows.map { ProjectPath.canonical($0.cwd) } + sidebarState.terminalProjects.values
        Task {
            await repoRoots.resolve(folders, afresh: afresh)
            sidebarState.noteWorktrees(repoRoots.roots)
        }
    }

    /// Asks about a session's folder as the session starts, and arms itself again. The panel's sweep would be late: a
    /// new worktree's row would first show as a project of its own, and with the panel closed nothing would ask, so
    /// its project's auto-accept would not cover it. A folder no other session is in may hold another repo than
    /// before, so it is asked again.
    func trackRepoFolders() {
        let live = withObservationTracking { sessions } onChange: { [weak self] in
            Task { @MainActor in self?.trackRepoFolders() }
        }
        let started = live.filter { !repoAskedSessions.contains($0.id) }
        let known = Set(live.filter { repoAskedSessions.contains($0.id) }.map(\.cwd))
        repoAskedSessions = Set(live.map(\.id))
        guard !started.isEmpty else { return }
        resolveRepoRoots(afresh: Set(started.map(\.cwd)).subtracting(known))
    }
}
