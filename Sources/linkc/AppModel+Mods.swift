import AppKit
import LinkCKit
import Observation

/// linkC mods in the app: the host, what it is told about, and how it speaks. The rules (trust, permissions,
/// events, failing loud) are `ModHost`'s in LinkCKit; this wires them to linkC's windows and state.
extension AppModel {
    /// Builds the mod host and starts it. A host that cannot start (no JavaScript time limit on this macOS,
    /// no Sucrase in the bundle) leaves mods off and says why, in the hint bar and in Settings > Mods.
    func startMods(coordinator: AppCoordinator, support: URL) {
        // Before the host exists, so a chosen theme that no mod can define (mods are off) is known to be missing.
        trackTheme()
        watchWebGraphics()
        let host: ModHost
        do {
            let directory = ModLoader.defaultUserModsDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var configuration = ModHost.Configuration(
                userModsDirectory: directory,
                storeDirectory: support.appendingPathComponent("mod-store", isDirectory: true),
                posts: ModPostLocation(root: support.appendingPathComponent("mod-posts", isDirectory: true)),
                trust: ModTrustStore(),
                transformer: try .bundled(),
                sessions: { [weak self, weak coordinator] in
                    guard let coordinator else { return [] }
                    return ModSessionSnapshot.list(
                        coordinator.store.sessions, tasks: { self?.inbox(for: $0)?.tasks ?? [] },
                        subagents: { coordinator.subagentRuns(of: $0) }, role: { coordinator.role(of: $0) })
                },
                sendToSession: { [weak coordinator] session, text, mod in
                    guard let found = coordinator?.store.session(id: session) else {
                        throw ModFailure(message: "no session \(session) is open")
                    }
                    try ModSessionDelivery.send(text, to: found, from: mod, inbox: InboxStore(workspaceRoot: found.cwd))
                },
                askTrust: { await ModTrustPrompt.ask($0) },
                toast: { [weak self] in self?.show($0) },
                playSound: { [weak self] in self?.play(sound: $0, for: $1) })
            configuration.connectors = .live(workspace: AppModWorkspace(report: { [weak self] message in
                NSLog("[linkC] %@", message)
                self?.surface(error: message)
            }))
            host = try ModHost(configuration: configuration)
        } catch {
            let message = "mods are off: \(error.localizedDescription)"
            NSLog("[linkC] %@", message)
            modsError = message
            surface(error: message)
            return
        }
        modHost = host
        coordinator.onModEvent = { [weak host] in host?.post($0) }
        modShortcutKey.start(for: self)
        trackModProjects()
        let projects = modProjects
        Task { await host.start(projects: projects) }
    }

    /// Web pages that macOS stopped drawing come back by themselves. Without the reports (they are for administrators)
    /// only the tab's own `Restart Page` is left, which the log says.
    private func watchWebGraphics() {
        do {
            try WebGraphics.shared.watch { [weak self] result in
                switch result {
                case .success:
                    self?.show(ModToast(mod: nil, text: "the graphics chip froze: web pages were restarted", tone: .attention))
                case .failure(let error):
                    NSLog("[linkC] web pages were not restarted after a graphics freeze: %@", error.localizedDescription)
                    self?.surface(error: "web pages may be blank: \(error.localizedDescription)")
                }
            }
        } catch {
            NSLog("[linkC] graphics freezes are not watched, web pages must be restarted by hand: %@", String(describing: error))
        }
    }

    /// `Restart Page` in a web tab's menu: a new graphics process, and the page loaded anew.
    func restartWebPage(_ content: ModWebContent) {
        do { try WebGraphics.shared.restart() } catch { surface(error: error.localizedDescription) }
        ModWebView.reload(content)
    }

    /// The projects whose repo mods load: every project the sidebar knows.
    private var modProjects: [String] {
        knownProjectPaths.union(sidebarState.projectOrder).sorted()
    }

    /// Hands mods the project list and `project.selected` as they change, and arms itself again, the way
    /// `StatusPanelController.observeModel` does.
    private func trackModProjects() {
        withObservationTracking {
            _ = modProjects
            _ = currentProject
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.modProjectsChanged()
                self?.trackModProjects()
            }
        }
    }

    private func modProjectsChanged() {
        guard let host = modHost else { return }
        let projects = modProjects
        Task { await host.setProjects(projects) }
        let selected = currentProject.map(ProjectPath.canonical)
        guard let selected, selected != announcedModProject else { return }
        announcedModProject = selected
        host.post(ModEvents.projectSelected(selected))
    }

    /// Draws with the theme the user chose, now and each time the mods' themes or the choice change: a theme mod
    /// that reloads with new colors recolors linkC live. A terminal copies its background once, so the open ones
    /// are repainted here.
    func trackTheme() {
        let choice = withObservationTracking {
            ThemeChoice.resolve(selected: preferences.selectedTheme, themes: modHost?.themes ?? [])
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackTheme() }
        }
        ThemeState.shared.apply(choice)
        for session in coordinator?.terminals.sessions ?? [] { TerminalStyle.repaint(session) }
    }

    /// A mod's `$.sound`: the macOS system sound with that name, started over if it is still playing. One that
    /// is not on this Mac, or that will not play, is said in the log and in the error strip, naming the mod,
    /// not ignored.
    private func play(sound name: String, for mod: ModID) {
        guard let sound = NSSound(named: NSSound.Name(name)) else {
            return soundFailed("sound \"\(name)\" is not on this Mac", for: mod)
        }
        sound.stop()
        guard sound.play() else { return soundFailed("sound \"\(name)\" would not play", for: mod) }
    }

    private func soundFailed(_ message: String, for mod: ModID) {
        NSLog("[linkC] mod %@: %@", mod.name, message)
        show(ModToast(mod: mod.name, text: "mod \(mod.name): \(message)", tone: .error))
    }

    /// A mod's `$.toast`, or a mod's failure. A failure takes the error strip, and a notification when the
    /// panel is hidden and nobody would see it; any other toast shows in the hint bar in the mod's tone.
    private func show(_ toast: ModToast) {
        guard toast.tone != .error else {
            surface(error: toast.text)
            if !panelVisible { coordinator?.postLocalNotification(title: "linkC mod", body: toast.text) }
            return
        }
        modToastTone = toast.tone
        modToast.show(toast.text)
    }
}

/// The question a repo mod asks before it runs for the first time.
@MainActor
enum ModTrustPrompt {
    static func ask(_ request: ModTrustRequest) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = request.title
        alert.informativeText = request.message
        alert.addButton(withTitle: "Trust")
        alert.addButton(withTitle: "Don't trust")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
