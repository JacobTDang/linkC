import LinkCKit

extension AppModel {
    var navigationDestination: NavigationDestination? {
        if let activeScreen { return .screen(activeScreen) }
        if let boardProject { return .board(project: boardProject) }
        if let splitProject {
            return .split(project: splitProject, pane: sidebarState.split(for: splitProject)?.focusedLive(in: splittableIDs(in: splitProject)))
        }
        if let appTab {
            return .app(id: appTab.id, project: appTab.project, folder: appTab.folder, name: appTab.name)
        }
        if let modTabRef { return .modTab(surfaceID: modTabRef.surfaceID, project: modTabRef.project) }
        if let browserProject { return .browser(project: browserProject) }
        return selectedId.map(NavigationDestination.session)
    }

    /// `move`: the way the new place is reached, when it is not a pick from the tabs or the tree.
    func recordNavigationVisit(_ move: NavigationMove? = nil) {
        guard !isNavigatingHistory, let destination = navigationDestination, destination != navigationHistory.current else { return }
        navigationHistory.visit(destination, move: move ?? pickMove(to: destination))
    }

    /// Toward a tab or row before the last one is back, toward one after it forward.
    private func pickMove(to destination: NavigationDestination) -> NavigationMove {
        guard let last = navigationHistory.current.flatMap(tabID), let id = tabID(of: destination) else { return .forward }
        let tabs = projectTabs.map(\.id)
        let order = tabs.contains(last) && tabs.contains(id) ? tabs : treeRowIDs
        return .pick(id, after: last, in: order)
    }

    private func tabID(of destination: NavigationDestination) -> String? {
        switch destination {
        case .session(let id), .app(let id, _, _, _): id
        case .screen: nil
        case .board(let project): ProjectTabs.boardID(project)
        case .modTab(let surfaceID, _): ProjectTabs.modTabID(surfaceID: surfaceID)
        case .split(_, let pane): pane
        case .browser(let project): ProjectTabs.browserID(canonical: project)
        }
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

    /// ⌥H / ⌥J / ⌥K / ⌥L / ⌥W / ⌥U panel navigation, delete, and undo.
    func performPanelAction(_ action: VimArrowShortcut.PanelAction) {
        switch action {
        case .move(let direction):
            navigatePanel(direction)
        case .delete:
            closeCurrentPanel()
        case .undo:
            undoClosePanel()
        }
    }

    /// ⌥H / ⌥J / ⌥K / ⌥L: when the left column is open, ⌥J/⌥K step down/up through its visible rows;
    /// when it is collapsed (or with ⌥H/⌥L), they move between open split panes or project tabs.
    func navigatePanel(_ direction: VimArrowShortcut.Direction) {
        switch direction {
        case .down, .up:
            let forward = (direction == .down)
            let leftOpen = !preferences.leftColumnCollapsed || !leftColumnCanFold
            if leftOpen {
                let tree = sidebarSections()
                let visible = tree.projects.flatMap { $0.isExpanded ? $0.rowIDs : [] } + tree.unfiled.map(\.id)
                let ids = visible.isEmpty ? treeRowIDs : visible
                if ids.count > 1, let next = VimArrowShortcut.nextID(in: ids, current: selectedId, forward: forward) {
                    focus(next)
                    return
                }
            }
            // When the left column is closed, ⌥J moves left and ⌥K moves right across open panels.
            cycleOpenPanel(forward: direction == .up)
        case .left, .right:
            cycleOpenPanel(forward: direction == .right)
        }
    }

    private func cycleOpenPanel(forward: Bool) {
        if let split = splitProject {
            let members = liveSplitMembers(in: split)
            let current = sidebarState.split(for: split)?.focusedLive(in: Set(members)) ?? selectedId
            if let next = VimArrowShortcut.nextID(in: members, current: current, forward: forward) {
                focusInSplit(next, in: split)
                return
            }
        }
        let tabs = projectTabs
        if let tab = ProjectTabs.cycle(from: selectedTabID, in: tabs, backwards: !forward) {
            select(tab)
            return
        }
        if let next = VimArrowShortcut.nextID(in: treeRowIDs, current: selectedId, forward: forward) {
            focus(next)
        }
    }

    /// ⌥W: closes/deletes the active tab (including the focused pane in a split) or selected session/terminal.
    func closeCurrentPanel() {
        if let split = splitProject,
           let focused = sidebarState.split(for: split)?.focusedLive(in: Set(liveSplitMembers(in: split))),
           let tab = projectTabs.first(where: { $0.id == focused }) {
            close(tab)
            return
        }
        if let tabId = selectedTabID, let tab = projectTabs.first(where: { $0.id == tabId }) {
            close(tab)
            return
        }
        guard let id = selectedId else { return }
        if sessions.contains(where: { $0.id == id && $0.state != .ended }) {
            closedPanelUndoStack.append(.agent(id: id))
            stop(id)
        } else if shellRows.contains(where: { $0.id == id }) {
            closedPanelUndoStack.append(.terminal(id: id))
            stopShell(id)
        }
    }

    /// ⌥U: restores the most recently closed tab, session, or terminal.
    func undoClosePanel() {
        while let item = closedPanelUndoStack.popLast() {
            switch item {
            case .board(let project):
                if !preferences.isBoardAdded(to: project) {
                    addBoard(to: project)
                    return
                }
            case .browser(let project):
                if !browsers.isAdded(in: ProjectTabs.standardized(project)) {
                    addBrowser(in: project)
                    return
                }
            case .agent(let id):
                if let session = restorables.first(where: { $0.id == id }) {
                    restore(session)
                    return
                }
            case .terminal(let id):
                if let shell = restorableShells.first(where: { $0.id == id }) {
                    restoreShell(shell)
                    return
                }
            }
        }
        if let session = restorables.last {
            restore(session)
        } else if let shell = restorableShells.last {
            restoreShell(shell)
        } else {
            navigationMessage.show("nothing to undo")
        }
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
        case .split(let project, let pane):
            let live = liveSplitMembers(in: project)
            return live.count >= 2 && pane.map(live.contains) != false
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
        case .split(let project, let pane):
            if let pane { showSplit(project, focusing: pane) } else { showSplit(project) }
        case .browser(let project):
            showBrowser(in: project)
        }
    }
}
