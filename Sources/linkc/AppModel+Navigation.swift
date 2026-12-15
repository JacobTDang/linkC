import LinkCKit

extension AppModel {
    var navigationDestination: NavigationDestination? {
        if let activeScreen { return .screen(activeScreen) }
        if let boardProject { return .board(project: boardProject) }
        if let splitProject { return .split(project: splitProject) }
        if let appTab {
            return .app(id: appTab.id, project: appTab.project, folder: appTab.folder, name: appTab.name)
        }
        if let modTabRef { return .modTab(surfaceID: modTabRef.surfaceID, project: modTabRef.project) }
        if let browserProject { return .browser(project: browserProject) }
        return selectedId.map(NavigationDestination.session)
    }

    func recordNavigationVisit() {
        guard !isNavigatingHistory, let destination = navigationDestination else { return }
        navigationHistory.visit(destination)
    }

    func navigateBack() {
        recordNavigationVisit()
        guard let destination = navigationHistory.back(where: isNavigationDestinationAlive) else { return }
        navigate(to: destination)
    }

    func navigateForward() {
        recordNavigationVisit()
        guard let destination = navigationHistory.forward(where: isNavigationDestinationAlive) else { return }
        navigate(to: destination)
    }

    func cycleAttention() {
        let ids = attentionItems().map(\.id)
        guard let id = AttentionCycler.nextID(in: ids, currentSelection: selectedId) else {
            navigationMessage.show("nothing needs you")
            return
        }
        navigationMessage.show(nil)
        focus(id)
    }

    private func isNavigationDestinationAlive(_ destination: NavigationDestination) -> Bool {
        guard destination.isBoardAvailable({ preferences.isBoardAdded(to: $0) }) else { return false }
        switch destination {
        case .session(let id):
            return sessions.contains { $0.id == id && $0.state != .ended } || shellRows.contains { $0.id == id }
        case .screen, .board:
            return true
        case .app(let id, let project, let folder, _):
            return sidebarState.openApps(in: project).contains {
                $0.folder == folder && ProjectTabs.appTabID(project: project, folder: $0.folder) == id
            }
        case .modTab(let surfaceID, let project):
            return modTabSurface(surfaceID: surfaceID, in: project) != nil
        case .split(let project):
            return liveSplitMembers(in: project).count >= 2
        case .browser(let project):
            return browsers.isAdded(in: project)
        }
    }

    private func navigate(to destination: NavigationDestination) {
        isNavigatingHistory = true
        defer { isNavigatingHistory = false }
        switch destination {
        case .session(let id):
            showSessionFullSize(id)
        case .screen(let screen):
            open(screen)
        case .board(let project):
            showBoard(project)
        case .app(let id, let project, let folder, let name):
            showApp(AppTabRef(id: id, project: project, folder: folder, name: name))
        case .modTab(let surfaceID, let project):
            showModTab(surfaceID: surfaceID, in: project)
        case .split(let project):
            showSplit(project)
        case .browser(let project):
            showBrowser(in: project)
        }
    }
}
