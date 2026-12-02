import LinkCKit

extension AppModel {
    /// The agent cards of session `id`'s repo, for the inspector. Built from the list the coordinator
    /// publishes and the repos git already named: it reads, never asks.
    func agentsColumn(for id: String) -> AgentsColumn? {
        guard let coordinator, sessions.contains(where: { $0.id == id }) else { return nil }
        return AgentsColumn.build(projects: coordinator.knownProjects.projects, limits: coordinator.knownProjects.limits,
                                  roots: repoRoots.roots, selectedId: id)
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

    /// Asks git for the repo of each known project folder it has not named yet. Part of the panel's
    /// sweep; git runs off the main thread, so the sweep does not wait for it.
    func resolveRepoRoots() {
        guard let coordinator else { return }
        let folders = coordinator.knownProjects.projects.map(\.path)
        let roots = repoRoots
        Task { await roots.resolve(folders) }
    }
}
