import LinkCKit

/// The Browser tab: added from `+`, one per project, showing its repository's Chrome.
extension AppModel {
    /// `+ → Browser`: adds the repository's Browser, starts its Chrome and shows the tab.
    func addBrowser(in project: String) {
        let canonical = ProjectTabs.standardized(project)
        showBrowser(in: canonical)
        Task {
            _ = await browsers.add(in: canonical) { [weak self] in self?.surface(error: $0) }
        }
    }

    /// How many linkC sessions have a tab open in `project`'s browser now.
    func browserAgentCount(in project: String) -> Int {
        guard let root = browsers.root(of: ProjectTabs.standardized(project)) else { return 0 }
        return browsers.sessionsUsing[root]?.count ?? 0
    }

    /// Closing the Browser tab: stops its Chrome, removes its browser file, clears the flag, and takes it
    /// out of the split.
    func closeBrowser(in project: String) {
        let canonical = ProjectTabs.standardized(project)
        guard let root = browsers.root(of: canonical) else { return }
        let id = ProjectTabs.browserID(canonical: canonical)
        for member in sidebarState.projectsWithSplits where sidebarState.split(for: member)?.members.contains(id) == true {
            removeFromSplit(id, in: member)
        }
        browsers.close(root: root)
        pruneTornOff()
        if browserProject == canonical { showBoard(canonical) }
    }
}
