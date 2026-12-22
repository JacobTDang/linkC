import Foundation
import LinkCKit
import Observation

/// App tabs: opening, starting and closing the local web apps a project can host. Nothing here
/// starts a process on its own — only `openApp`, `startApp` (Start/Retry) and the launch path
/// that calls them ever does.
extension AppModel {
    /// Follow only projects explicitly opted in through the user's linkC preferences.
    func trackProjectAppLifecycle() {
        let project = withObservationTracking {
            currentProject.map(ProjectTabs.standardized)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackProjectAppLifecycle() }
        }
        let allowed = UserDefaults.standard.stringArray(forKey: "LinkCProjectAppAutoStart") ?? []
        let target = project.flatMap { p in allowed.contains(where: { ProjectTabs.standardized($0) == p }) ? p : nil }
        guard target != autoAppProject else { return }
        if let previous = autoAppProject {
            for open in sidebarState.openApps(in: previous) {
                let id = ProjectTabs.appTabID(project: previous, folder: open.folder)
                if ProjectTabs.standardized(open.folder) == previous { appProcesses[id]?.stop() }
            }
        }
        autoAppProject = target
        guard let target, let entry = apps(in: target).first(where: { $0.source == .project }), case .success = entry.manifest else { return }
        sidebarState.openApp(OpenApp(folder: entry.folder, name: entry.name), in: target)
        let id = ProjectTabs.appTabID(project: target, folder: entry.folder)
        startApp(AppTabRef(id: id, project: target, folder: entry.folder, name: entry.name))
    }
    /// One open app tab: the tab id, the project it belongs to, and the app's folder and name.
    struct AppTabRef: Equatable {
        let id: String
        let project: String
        let folder: String
        let name: String
    }

    /// The apps this project can open: its own `.linkc/app.json`, then the ones registered in
    /// Settings. Read fresh (on the catalog's short TTL) every call.
    func apps(in project: String) -> [LinkCAppEntry] {
        appCatalog.apps(inProject: project, settings: preferences.linkCApps)
    }

    /// Opens (or re-selects) an app tab and starts it. Called from the strip's and the sidebar's
    /// + menus — the only places besides Start/Retry that ever start an app.
    func openApp(_ entry: LinkCAppEntry, in project: String) {
        if case .failure(let error) = entry.manifest {
            surface(error: error.localizedDescription)
            return
        }
        sidebarState.openApp(OpenApp(folder: entry.folder, name: entry.name), in: project)
        let id = ProjectTabs.appTabID(project: project, folder: entry.folder)
        let ref = AppTabRef(id: id, project: ProjectTabs.standardized(project), folder: entry.folder, name: entry.name)
        showApp(ref)
        startApp(ref)
    }

    /// Starts (or restarts) an app tab's process. The only path that runs the app's command —
    /// reached from `openApp` and from the pane's Start/Retry buttons, never automatically.
    func startApp(_ ref: AppTabRef) {
        guard let entry = apps(in: ref.project).first(where: { $0.folder == ref.folder }) else {
            surface(error: "\(ref.name): no app is configured at \(ref.folder) any more.")
            return
        }
        switch entry.manifest {
        case .failure(let error):
            surface(error: error.localizedDescription)
        case .success(let manifest):
            let process = appProcesses[ref.id]
                ?? LinkCAppProcess(folder: ref.folder, manifest: manifest, ledger: appGroupLedger)
            appProcesses[ref.id] = process
            switch process.state {
            case .starting, .running:
                return // already on its way: reopening the app just selects its tab
            case .asleep, .failed, .exited:
                process.manifest = manifest
                // Drop the cached web view before starting: a restart can coincidentally land on
                // the very same port, which `AppWebView.updateNSView`'s URL comparison alone
                // can't tell apart from "unchanged" — losing the cache forces a fresh `WKWebView`
                // and a fresh load in `makeNSView` instead.
                appWebViews[ref.id] = nil
                process.start()
            }
        }
    }

    /// The open app tab for a tab id in the current project — turning a bare id back into its
    /// full `AppTabRef`, the way both `select` (a click in the strip) and `closeApp` need to.
    /// Nil when there is no current project or no open app tab matches.
    func openAppRef(forTab id: String) -> AppTabRef? {
        guard let project = currentProject else { return nil }
        return openAppRef(forTab: id, in: project)
    }

    /// The open app tab for `id` in an explicit project, whichever project is current.
    func openAppRef(forTab id: String, in project: String) -> AppTabRef? {
        let project = ProjectTabs.standardized(project)
        guard let open = sidebarState.openApps(in: project)
                  .first(where: { ProjectTabs.appTabID(project: project, folder: $0.folder) == id })
        else { return nil }
        return AppTabRef(id: id, project: project, folder: open.folder, name: open.name)
    }

    /// Stops the tab's process (fire-and-forget — quitting is the only path that waits) and
    /// forgets it, then removes the tab from the strip.
    func closeApp(_ tab: ProjectTab) {
        guard let open = openAppRef(forTab: tab.id) else { return }
        appProcesses[tab.id]?.stop()
        appProcesses[tab.id] = nil
        appWebViews[tab.id] = nil
        sidebarState.closeApp(folder: open.folder, in: open.project)
        clearAppTab(matching: tab.id)
    }

    /// Stops an in-flight start (or a running app), the pane's Cancel button — the tab itself
    /// stays open, back at `.asleep` so Start can run again. `closeApp` is what also forgets
    /// the tab.
    func stopApp(_ ref: AppTabRef) {
        appProcesses[ref.id]?.stop()
    }
}
