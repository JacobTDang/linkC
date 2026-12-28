import SwiftUI
import AppKit
import WebKit
import LinkCKit

/// The entry point. It decides, before any of the app exists, whether this copy may run at all: one
/// started inside a linkC terminal, or beside a linkC already running, exits without restoring a session
/// or starting anything (`AppInstanceGuard`).
@main
enum LinkCMain {
    static func main() {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppInstanceGuard.bundleIdentifier)
            .map(\.processIdentifier)
        let decision = AppInstanceGuard.decide(
            environment: ProcessInfo.processInfo.environment, ownPid: ownPid, runningPids: running)
        if case .exit(let reason) = decision {
            NSLog("[linkC] not starting: %@", reason)
            exit(EXIT_FAILURE)
        }
        LinkCApp.main()
    }
}

struct LinkCApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    // The status item and panel are built by the AppDelegate/StatusPanelController, not by
    // SwiftUI. This scene exists only to satisfy `App`; an accessory app never shows it. While a
    // torn-off window makes linkC a regular app, its App menu would offer "Settings…" (⌘,) and open
    // this empty scene: the command group removes the item and its shortcut.
    var body: some Scene {
        Settings { EmptyView() }
            .commands { CommandGroup(replacing: .appSettings) {} }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var panelController: StatusPanelController?
    private var tornOffWindows: TornOffWindows?
    private var hotKey: GlobalHotKey?
    /// Links that arrived before start-up finished: a link can launch linkC, and the session it names
    /// may be one start-up is about to bring back.
    private var pendingLinks: [URL] = []
    private var hasStarted = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar utility: no Dock icon, no main window.
        NSApp.setActivationPolicy(.accessory)
        // A web page asks for the spell checker as it takes the cursor, and the first ask waits for macOS to list its
        // services, a third of a second at times: wait for it here, before there is a window to freeze.
        _ = NSSpellChecker.shared
        panelController = StatusPanelController(model: model)
        model.onShowPanel = { [weak self] in self?.panelController?.present(activating: true) }
        hotKey = GlobalHotKey { [weak self] in self?.panelController?.togglePanel() }
        applyHotKeyPreference()
        observeHotKeyPreference()
        Task {
            await model.start()
            hasStarted = true
            let links = pendingLinks
            pendingLinks = []
            for url in links { openLink(url) }
            // A failed start-up leaves nothing live, and the panel shows why: no windows to open.
            guard model.setupError == nil else { return }
            // Start-up has restored the terminals and pruned the windows whose terminal or split did
            // not come back, so only live ones open.
            tornOffWindows = TornOffWindows(model: model)
        }
    }

    /// `linkc://session/<id>` links, registered in Info.plist by build-app.sh.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard hasStarted else {
            pendingLinks.append(contentsOf: urls)
            return
        }
        for url in urls { openLink(url) }
    }

    /// Selects the link's session, then shows the panel whatever happened: the session, or why it
    /// could not be shown. Selecting alone shows nothing when the panel is hidden and the session was
    /// already selected.
    private func openLink(_ url: URL) {
        model.openLink(url)
        panelController?.present(activating: true)
    }

    /// Re-registers the global shortcut whenever the preference changes — the same
    /// `withObservationTracking` re-arm loop StatusPanelController uses.
    private func observeHotKeyPreference() {
        withObservationTracking {
            _ = model.preferences.hotKeyPreset
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyHotKeyPreference()
                self.observeHotKeyPreference()
            }
        }
    }

    private func applyHotKeyPreference() {
        guard let hotKey else { return }
        let preset = model.preferences.hotKeyPreset
        guard let keyCode = preset.keyCode, let modifiers = preset.carbonModifiers else {
            hotKey.unregister()
            return
        }
        do {
            try hotKey.register(keyCode: keyCode, modifiers: modifiers)
        } catch {
            model.surface(error: "Global shortcut unavailable: \(error.localizedDescription)")
        }
    }

    /// Closing the last torn-off window must not quit the menu-bar app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = terminateReply()
        // Quitting is not the user closing the windows: they stay saved and reopen on the next launch.
        if reply == .terminateNow { tornOffWindows?.prepareForQuit() }
        return reply
    }

    /// Guard against losing running sessions: quitting linkC ends the claude processes it hosts.
    private func terminateReply() -> NSApplication.TerminateReply {
        // Tapping "Install & restart" already consented to exactly this quit — the swap
        // helper is waiting on our exit, so the warning would only stall it.
        if model.updateInProgress { return .terminateNow }
        // Running dev terminals count too — quitting kills them, and they come back as
        // relaunchable rows (a fresh shell, no scrollback), which the copy says plainly.
        // Exited terminals have nothing to kill. A terminal an agent runs in is one of them, and
        // counts once: as that terminal, since it is not offered back as a session.
        guard let warning = QuitWarningBuilder.build(
            sessionCount: model.sessions.count { !$0.adoptedTerminal },
            runningTerminalCount: model.shellRows.count { $0.state == .running }
        ) else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = warning.title
        alert.informativeText = warning.message
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationDidResignActive(_ notification: Notification) {
        model.flushStateToDisk()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}

/// Observable app state backing the panel. Holds the coordinator once preflight succeeds, or
/// a setup error to show the user. Owns the terminal manager so the coordinator's watch probe
/// and the panel's terminal view share one source of truth.
@MainActor
@Observable
final class AppModel {
    private(set) var coordinator: AppCoordinator?
    /// Posts linkC's events to the user's Discord webhooks (Settings > Discord).
    private(set) var discord: DiscordNotifier<ContinuousClock>?
    private(set) var setupError: String?
    /// The error strip's message: shown for a few seconds, then cleared, so a one-off failure is
    /// loud without lingering. Empty messages never show.
    let errorFlash = FlashMessage()
    /// Surfaced when a one-off action (e.g. launching a session) fails — shown inline without
    /// tearing down the whole panel. Failing loud, not silent. Setting it shows a new flash;
    /// setting nil clears the strip at once.
    private(set) var lastError: String? {
        get { errorFlash.text }
        set { errorFlash.show(newValue) }
    }
    /// Start-up notices waiting for the panel to open (see `start()`). Holds the joined text for
    /// every notice queued before the panel is visible (mod install failure, update-swap, …).
    private var pendingStartNotice: String?
    /// Whether the menu-bar panel itself is currently on screen — not a torn-off window. Feeds
    /// `onScreenSessionId` and the coordinator's watch probe, and gates the usage-refresh timer — no
    /// panel, no polling. The coordinator's sweep follows the panel or any window: `syncSweepVisibility()`.
    var panelVisible = false {
        willSet {
            // Hiding the panel takes the open terminal off screen: record it as seen first.
            if !newValue { markOnScreenSeen() }
        }
        didSet {
            cornerAlerts.isOnScreen = panelVisible
            syncSweepVisibility()
            updateUsageTimer()
            updateSystemMonitor()
            if !panelVisible {
                // The inspector laid over the center closes with the panel, so it does not reopen with it.
                inspectorOverlayOpen = false
                flushStateToDisk()
            } else if !oldValue {
                if let notice = pendingStartNotice {
                    pendingStartNotice = nil
                    lastError = notice
                }
                // Not a sweep tick behind: sample what changed while the panel was hidden.
                sampleSidebar()
            }
        }
    }

    /// Flush all session, shell, and selection state to disk in real-time.
    public func flushStateToDisk() {
        for board in boards.values { board.saveNow() }
        shells?.prepareForShutdown()
        coordinator?.prepareForShutdown(selectedId: selectedId)
        if let selectedId {
            UserDefaults.standard.set(selectedId, forKey: "LinkCLastSelectedSessionId")
        }
        UserDefaults.standard.set(boardProject, forKey: "LinkCLastBoardProject")
    }

    /// Live usage state: per-session context, tokens and cost.
    let usage = UsageTracker()
    /// linkC's own settings (hotkey preset, panel toggles) — UserDefaults-backed.
    let preferences = AppPreferences()
    /// The system bar's readings, running only while the bar shows.
    let systemMonitor = SystemMonitor()
    /// When each session was last on screen — decides whether a finished turn still reads coral.
    let attention = SessionAttention()
    /// The sidebar's remembered project order, expansion, and open sections.
    let sidebarState = SidebarState()
    /// Codex's own rate-limit snapshot, re-read off the main thread. nil until the first read lands.
    private(set) var codexUsage: AgentUsage?
    /// agy's and dsh's usage, each asked of the agent itself (`refreshUsage`). An agent not yet
    /// asked, or turned off, has no entry.
    private(set) var askedUsage = AskedUsage()
    /// The sidebar's non-observable inputs, published by `sampleSidebar()` only when they change.
    let sidebarSignal = SidebarSignalFeed()
    /// The repo of each folder in use, for the inspector's repo list, the tree's worktrees and auto-accept. Filled by
    /// the panel's sweep (`resolveRepoRoots`) and as a session starts (`trackRepoFolders`).
    let repoRoots = RepoRoots()
    /// Whether linkC opens at login, for Settings.
    let loginItem = LoginItemStatus(read: { LoginItem.isEnabled }, write: { try await LoginItem.setEnabled($0) })
    /// The sessions whose folder `trackRepoFolders` has asked about.
    @ObservationIgnored var repoAskedSessions: Set<String> = []

    /// linkC's alerts while the panel shows, as cards in its corner.
    let cornerAlerts = CornerAlerts(idleTime: { ScreenAttendance.idleTime })

    /// Shows `alert` in the panel's corner. False while the panel, or the screen, cannot be seen: macOS shows it then.
    func showInCorner(_ alert: LinkCAlert) -> Bool {
        guard panelVisible, !ScreenAttendance.isScreenOff else { return false }
        cornerAlerts.show(alert)
        return true
    }

    /// A click on a card: its session opens; an alert about none is only put away.
    func open(_ alert: LinkCAlert) {
        cornerAlerts.dismiss(alert.id)
        if let id = alert.session?.id { focus(id) }
    }

    /// Surface a one-off failure in the panel's hint bar (fail loud, stay standing).
    func surface(error message: String) { lastError = message }
    /// The prompt block's model: routes a typed task to an agent. Nil until start-up has a coordinator.
    private(set) var promptBar: PromptBar?
    /// Bumped by ⌘K; the prompt bar takes the cursor on each change.
    private(set) var promptBarFocusRequests = 0
    /// The ⌘K prompt block shows at the bottom of the center while open.
    var promptBarOpen = false
    /// ⌥Q dictation into the focused terminal. Nil until start-up has built it (`startDictation()`).
    var dictation: DictationController?
    /// The local key monitor for ⌥Q and Esc, installed by `startDictation()`.
    let dictationKey = DictationKey()
    enum ClosedPanelItem: Equatable {
        case board(project: String)
        case browser(project: String)
        case agent(id: String)
        case terminal(id: String)
    }
    /// Stack of recently closed panels/sessions for ⌥U undo.
    @ObservationIgnored var closedPanelUndoStack: [ClosedPanelItem] = []

    /// ⌥A/⌥S/⌥D while a linkC window is key.
    @ObservationIgnored let navigationKey = NavigationKey()
    /// ⌥H/⌥J/⌥K/⌥L → ←/↓/↑/→ while a linkC window is key.
    @ObservationIgnored let vimArrowKey = VimArrowKey()
    @ObservationIgnored var navigationHistory = NavigationHistory<NavigationDestination>()
    @ObservationIgnored var isNavigatingHistory = false
    /// A non-error status from an app-wide navigation key.
    let navigationMessage = FlashMessage()
    /// The right column (the inspector or the mod canvas) shows as an overlay over the center, when it does
    /// not fit beside it.
    var inspectorOverlayOpen = false
    /// `▐`: flips the right column's saved preference where it fits beside the center, else the overlay.
    func toggleInspector(_ columns: ShellColumns) {
        switch columns.toggle {
        case .flipPreference:
            switch columns.rightContent {
            case .inspector: preferences.showsInspector.toggle()
            case .canvas: preferences.showsCanvas.toggle()
            }
            inspectorOverlayOpen = false
        case .flipOverlay:
            inspectorOverlayOpen.toggle()
        }
    }

    /// The hint bar's × on an error.
    func dismissError() { lastError = nil }
    /// Runs linkC mods; nil when they could not start (`modsError` says why) or before `start()`.
    /// Built and wired by `AppModel+Mods.swift`.
    var modHost: ModHost?
    /// Why mods did not start, for Settings > Mods.
    var modsError: String?
    /// A mod's `$.toast`, shown in the hint bar like an error is, in the tone the mod chose.
    let modToast = FlashMessage()
    var modToastTone = ModTone.primary
    /// ⌘/⌃/⌥ shortcuts of mod commands, while a linkC window is key.
    @ObservationIgnored let modShortcutKey = ModShortcutKey()
    /// The project `project.selected` last announced to mods.
    @ObservationIgnored var announcedModProject: String?
    /// The prompt field has the keyboard: the hint bar's badge reads PROMPT.
    var promptBarFocused = false
    /// ⌘K: open the prompt block and put the cursor in it. The flag is set only while a block can mount
    /// (the prompt model exists, a project is open and no screen covers it), so a block that mounts later
    /// never takes the keyboard on its own.
    func focusPromptBar() {
        guard promptBar != nil else {
            NSLog("[linkC] the prompt block is not available yet: start-up has not built it")
            return
        }
        // A ⌘K that lands while a screen fades in or the project fades out has no block to open.
        guard activeScreen == nil, currentProject != nil else { return }
        promptBarOpen = true
        promptBarFocusRequests += 1
    }
    /// The prompt block closes: Esc on an empty field, the field losing the keyboard with nothing typed, or
    /// the block leaving the screen. With `returnFocus` (Esc) the keyboard goes back to the selected
    /// terminal on the next main-queue turn, when that terminal shows in the panel. Nothing else has
    /// a view to give it to: the Board, a split, an app, or a terminal that lives in a window.
    func closePromptBar(returnFocus: Bool = false) {
        promptBarOpen = false
        promptBarFocused = false
        if returnFocus { giveSelectedTerminalTheKeyboard() }
    }

    private func giveSelectedTerminalTheKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let id = self.selectedId, self.host(of: id) == nil,
                  let view = self.terminalSession(id)?.terminalView else { return }
            view.window?.makeFirstResponder(view)
        }
    }

    /// A subagent opened for reading from the tab row's subagents menu; it replaces the terminal until
    /// dismissed, and goes when the selection changes.
    var readingAgent: AgentRun?

    /// Copies `Resources/mods` into Application Support. No-op when this launch has no bundled
    /// mods folder (a bare `swift run`). Failures are logged and shown like other start-up notices.
    private func installBundledMods(coordinator: AppCoordinator) {
        guard let bundleMods = BundledMods.bundleModsDirectory() else { return }
        do {
            let notices = try BundledMods(
                bundleModsDirectory: bundleMods,
                installDirectory: BundledMods.defaultInstallDirectory
            ).install()
            // A notice that is still true is logged each launch but shown once; it is shown again
            // if it goes and comes back.
            let key = "LinkCBundledModNoticesSaid"
            let fresh = BundledMods.unsaid(notices, saidBefore: UserDefaults.standard.stringArray(forKey: key) ?? [])
            UserDefaults.standard.set(notices, forKey: key)
            notices.forEach { NSLog("[linkC] %@", $0) }
            for message in fresh {
                coordinator.postLocalNotification(title: "linkC", body: message)
                enqueueStartNotice(message)
            }
        } catch {
            let message = error.localizedDescription
            NSLog("[linkC] %@", message)
            coordinator.postLocalNotification(title: "linkC", body: message)
            enqueueStartNotice(message)
        }
    }

    /// Show a start-up notice in the hint bar, or queue it until the panel opens. Appends when
    /// another notice is already pending so a mod failure and an update-swap notice both surface
    /// the hint bar's single line (joined with a middle dot).
    private func enqueueStartNotice(_ message: String) {
        if panelVisible {
            lastError = StartNoticeText.joining(lastError, message)
        } else {
            pendingStartNotice = StartNoticeText.joining(pendingStartNotice, message)
        }
    }
    /// Refreshes usage while the panel is visible; hook events cover the rest of the time.
    @ObservationIgnored private var usageTimer: Timer?
    @ObservationIgnored private var refreshSchedule = RefreshSchedule.panel
    @ObservationIgnored private var cachedInboxes: [String: Inbox] = [:]
    @ObservationIgnored private var lastInboxFetch: [String: Date] = [:]

    public var globalDashboardData: GlobalDashboardData?
    public var projectDashboardData: [String: ProjectDashboardData] = [:]

    public func refreshDashboard(workspacePath: String? = nil) async {
        guard let coordinator = self.coordinator else { return }
        let global = await coordinator.fetchGlobalDashboardAsync()
        self.globalDashboardData = global
        if let ws = workspacePath {
            let norm = ProjectPath.canonical(ws)
            let project = await coordinator.fetchProjectDashboardAsync(workspacePath: norm)
            self.projectDashboardData[norm] = project
        }
    }

    var sessions: [Session] { coordinator?.store.sessions ?? [] }
    /// Previous sessions no longer live — restorable from `+ new` > Restore earlier.
    var restorables: [RestorableSession] { coordinator?.restorableStore.restorables ?? [] }
    var selectedId: String? { coordinator?.terminals.selectedId }

    var selectedTerminal: TerminalSession? {
        guard let id = selectedId else { return nil }
        return coordinator?.terminals.session(id: id)
    }

    func start() async {
        do {
            let preflight = try Preflight.resolve()
            let terminals = TerminalSessionManager()
            // Whatever moves the selection — a click, a restore, a notification, a terminal
            // exiting — the session leaving the screen is marked seen first.
            terminals.onSelectionWillChange = { [weak self] in
                self?.recordNavigationVisit()
                self?.markOnScreenSeen()
            }
            let prefs = preferences
            let coordinator = AppCoordinator(
                claudePath: preflight.claudePath,
                terminals: terminals,
                modelSettings: { prefs.agentModels },
                reportSharedBrowserFailure: { [weak self] message in self?.surface(error: message) },
                sidebarProjects: { [weak self] in self?.sidebarState.projectOrder ?? [] },
                isWatching: { [weak self] id in
                    guard let self, NSApp.isActive else { return false }
                    // The panel watches what it shows: a terminal that lives in a window is watched only
                    // while that window is the key one.
                    let inPanel = self.panelVisible && terminals.selectedId == id && self.host(of: id) == nil
                    return inPanel || self.keyWindowSessionId == id
                }
            )
            coordinator.showsAlertInPanel = { [weak self] in self?.showInCorner($0) ?? false }
            // A notification click reaches `focusSession` directly — never through `focus(_:)`
            // below — so this is the one place both paths funnel through: whichever one focused
            // a session, drop whatever was covering it.
            coordinator.onSessionFocused = { [weak self] id in
                self?.cornerAlerts.dismiss(id)
                self?.showSelection(opening: id)
                // One that shows already is not attached again, which is when a terminal takes the keyboard by itself.
                self?.giveSelectedTerminalTheKeyboard()
            }
            // A session the `linkc` command opened gets its own window; opening it brings linkC forward.
            coordinator.onCommandSessionOpened = { [weak self] id in
                self?.tearOff(.terminal(id), at: nil)
            }
            // linkC's events also go to Discord, for the webhooks set in Settings > Discord.
            let discord = DiscordNotifier(
                webhooks: DiscordWebhooks(secrets: KeychainSecretStore(), preferences: prefs),
                transport: URLSessionWebhookTransport(),
                clock: ContinuousClock(),
                notifyUser: { [weak coordinator] title, body in
                    coordinator?.postLocalNotification(title: title, body: body)
                }
            )
            coordinator.onEvent = { [weak discord] event in discord?.post(event) }
            self.discord = discord
            coordinator.startsToolServersOnFirstUse = { prefs.startsToolServersOnFirstUse }
            coordinator.switchedOffToolServers = { prefs.switchedOffToolServers }
            try coordinator.start()
            browsers.configure(browser: coordinator.sharedBrowser, preferences: prefs)
            coordinator.usageTracker = usage
            // The action line the inspector shows also goes to projects.json, for a panel beside
            // another session.
            coordinator.sessionAction = { [weak self] in self?.currentActivity($0) }
            coordinator.sessionTitles = { [weak self] in self?.sessionTitles ?? [:] }
            // Codex's plan reading, which the app keeps, goes to projects.json beside Claude's.
            coordinator.agentUsage = { [weak self] in [self?.codexUsage].compactMap { $0 } }
            coordinator.acceptsPermissions = { [weak self] session in
                guard let self else { return false }
                return AutoAccept.covers(session, listedIn: projectPath(of: session), root: repoRoots.roots[session.cwd]) {
                    self.sidebarState.acceptsPermissions(in: $0)
                }
            }
            coordinator.acceptsMoves = { [weak self] folder in
                guard let self else { return false }
                return AutoAccept.covers(folder: folder) { self.sidebarState.acceptsPermissions(in: $0) }
            }
            coordinator.roleLabels = { [weak self] in self?.sidebarState.labels ?? [:] }
            coordinator.panelSweep = { [weak self] in
                self?.browsers.sampleSessions()
                await self?.sampleShells()
                self?.sampleSidebar()
                self?.resolveRepoRoots()
            }
            self.coordinator = coordinator
            trackRepoFolders()
            let promptBar = PromptBar(services: coordinator.promptBarServices(
                folder: { [weak self] in self?.currentProject },
                commands: { [weak self] project in self?.modHost?.commands(for: project) ?? [] },
                runCommand: { [weak self] command in self?.modHost?.run(command) },
                labelled: { [weak self] in self?.sidebarState.orchestrators ?? [] },
                projectOf: { [weak self] session in self?.projectPath(of: session) ?? session.cwd }))
            // The bar's session is selected as it opens: show it, as the New menu's does.
            promptBar.onOpened = { [weak self] id in
                guard let self else { return }
                self.showSelection()
                if let cwd = self.sessions.first(where: { $0.id == id })?.cwd { self.recents?.record(cwd) }
            }
            promptBar.onSent = { [weak self] id in self?.focus(id) }
            self.promptBar = promptBar
            self.mcpServers = MCPServerService(claudePath: preflight.claudePath)
            self.skills = SkillsService(claudePath: preflight.claudePath)
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let linkCSupport = support.appendingPathComponent("linkC", isDirectory: true)
            self.shells = ShellCoordinator(terminals: terminals, manifestDir: linkCSupport)
            // An agent started in one of these terminals becomes a session of the coordinator while it runs.
            coordinator.shells = self.shells
            // A crash or force quit of a previous launch can leave app groups running with
            // nothing left to stop them — catch those before anything else starts.
            appGroupLedger.stopLeftovers()
            self.shells?.restoreActiveShells()
            // Restore has run: a window whose terminal or split did not come back must not open.
            pruneTornOff()
            // Windows restored and kept, or a panel open already, keep the sweep running.
            syncSweepVisibility()
            // A filing is dropped only when its terminal is truly dismissed — keep it for a live
            // terminal, and for one still offered back in `+ new` > Restore earlier, so a terminal that
            // had exited by quit time, or whose folder was missing and so was skipped above, doesn't
            // lose it.
            let keptTerminals = Set(shellRows.map(\.id)).union(restorableShells.map(\.id))
            sidebarState.pruneTerminals(keeping: keptTerminals)
            // A role label stays while its session can come back: live or offered for restore. A
            // session started in a terminal takes the terminal's id, so the kept terminals count too.
            let keptSessions = Set(sessions.map(\.id)).union(restorables.map(\.linkcId)).union(keptTerminals)
            sidebarState.pruneLabels(keeping: keptSessions)
            // Forget remembered folders with no live session, no restorable session, and no filing.
            let standardized: (String) -> String = { ProjectPath.canonical($0) }
            var inUse = Set(sessions.map { standardized($0.cwd) })
            inUse.formUnion(restorables.map { standardized($0.cwd) })
            inUse = SidebarState.inUseProjects(sessionPaths: inUse, filed: sidebarState.terminalProjects)
            sidebarState.prune(keeping: inUse)
            if let lastId = UserDefaults.standard.string(forKey: "LinkCLastSelectedSessionId"),
               terminals.sessions.contains(where: { $0.id == lastId }) {
                terminals.select(lastId)
            }
            if let path = UserDefaults.standard.string(forKey: "LinkCLastBoardProject"),
               FileManager.default.fileExists(atPath: path), preferences.isBoardAdded(to: path) {
                showBoard(path)
            }
            if coordinator.terminals.selectedId != nil {
                self.activeScreen = nil
            }
            self.toolServers = ToolServerService()
            self.recents = RecentFoldersStore(directory: linkCSupport)
            startDictation()
            navigationKey.start(for: self)
            trackSystemBarSwitch()
            vimArrowKey.start(for: self)
            // Ship each bundled mod into Application Support before the rest of start continues;
            // a failure is loud (log + notice + hint bar) the same way an update-swap notice is.
            installBundledMods(coordinator: coordinator)
            startMods(coordinator: coordinator, support: linkCSupport)
            trackProjectAppLifecycle()
            // The swap that installed this build ran with no app to tell: what it left for the
            // user (a failed install, or grants about to be lost) is posted now, and shown again
            // in the hint bar the next time the panel opens — the panel is hidden at launch.
            if let notice = UpdateSwap.takeNotice() {
                coordinator.postLocalNotification(title: "linkC update", body: notice)
                enqueueStartNotice(notice)
            }
        } catch {
            setupError = error.localizedDescription
        }
    }

    /// MCP config + live health for the MCP Servers screen. Built in `start()` (needs the
    /// resolved claude path); does no I/O until the screen asks.
    private(set) var mcpServers: MCPServerService?
    /// The unified skills catalog + plugin toggles for the Skills screen. Same lifecycle.
    private(set) var skills: SkillsService?
    /// Dev terminals — plain login shells sharing the sessions' terminal manager, so both
    /// kinds live under the panel's single selection cursor.
    private(set) var shells: ShellCoordinator?
    /// The services his tools depend on — compose projects + standalone containers.
    private(set) var toolServers: ToolServerService?
    /// Folders sessions/terminals were launched in — backs the empty state's one-tap chips.
    private(set) var recents: RecentFoldersStore?

    /// Guards `refreshCodexUsage` against overlapping reads — the panel-open trigger and the
    /// 5-minute timer tick can otherwise land close enough together that a slow read (a large
    /// `.codex/sessions`) is still in flight when the next one starts.
    private var codexUsageRefreshInFlight = false

    /// Re-read Codex's own rate-limit snapshot. File IO only, and off the main actor: the reader
    /// reads the tail of the few newest rollouts, and the result lands back here.
    private func refreshCodexUsage() {
        guard !codexUsageRefreshInFlight else { return }
        codexUsageRefreshInFlight = true
        let reader = CodexUsageReader(
            sessionsDirectory: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/sessions"))
        Task.detached(priority: .utility) { [weak self] in
            let usage = reader.read()
            await MainActor.run {
                self?.codexUsage = usage
                self?.codexUsageRefreshInFlight = false
            }
        }
    }

    /// Ask an agent how much it has left, off the main actor, and keep the answer in `askedUsage`. An agent
    /// that is turned off is not asked, and an answer that lands after it was turned off is dropped.
    private func refreshUsage(of agent: AgentKind, read: @escaping @Sendable () async -> AgentUsage) {
        guard askedUsage.startAsking(agent, isEnabled: preferences.agentModels.isEnabled(agent)) else { return }
        Task.detached(priority: .utility) { [weak self] in
            let usage = await read()
            await MainActor.run {
                guard let self else { return }
                self.askedUsage.answered(agent, with: usage, isEnabled: self.preferences.agentModels.isEnabled(agent))
            }
        }
    }

    /// `agent` was turned on or off in Settings. Turned off, an agent that is asked for its usage loses its reading
    /// at once; turned on, it is asked right away rather than at the next five-minute poll.
    func agentSwitched(_ agent: AgentKind) {
        let isEnabled = preferences.agentModels.isEnabled(agent)
        askedUsage.switched(agent, isEnabled: isEnabled)
        guard isEnabled, let refresh = PanelRefresh.askingUsage(of: agent) else { return }
        refreshSchedule.recordRun(refresh, at: Date())
        runRefreshes([refresh])
    }

    /// Runs a reader that waits on a process on a dispatch thread: a wait of up to ten seconds would
    /// otherwise hold a thread of the cooperative pool (`LiveProcessRunner.runCapturing` does the same).
    private static func onDispatchThread(_ read: @escaping @Sendable () -> AgentUsage) async -> AgentUsage {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: read()) }
        }
    }

    /// The empty state shows up to three recent launch folders as chips.
    var recentFolders: [String] { Array((recents?.paths ?? []).prefix(3)) }

    /// The agent the empty state starts: Claude, or the first one on when Claude is off.
    var defaultAgent: AgentKind? { preferences.agentModels.enabledPeers.first }

    /// The chips' launch path: a new session in a known folder, no picker in the way.
    func startSession(in cwd: String, agent: AgentKind) {
        guard let coordinator else { return }
        do {
            lastError = nil
            try coordinator.newSession(cwd: cwd, agent: agent, mode: .new)
            showSelection()  // the new session is selected — show it
            recents?.record(cwd)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Spawns a teammate agent session in `cwd`, synthesizing and writing a handoff memo.
    func spawnTeammate(in cwd: String, agent: AgentKind) {
        guard let coordinator else { return }
        Task { @MainActor in
            do {
                lastError = nil
                try coordinator.spawnTeammate(in: cwd, agent: agent)
                recents?.record(cwd)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// "View logs" rides on dev terminals: a shell running `docker logs -f`, which becomes
    /// a normal exited row when the follow ends.
    func openContainerLogs(_ container: ContainerInfo) {
        openContainerCommand(
            "logs --tail 200 -f", container: container,
            title: "logs: \(container.composeService ?? container.name)"
        )
    }

    /// A shell INSIDE the container — sh, which every image has; bash is one keystroke away
    /// when the image ships it.
    func openContainerExec(_ container: ContainerInfo) {
        openContainerCommand(
            "exec -it", container: container, suffix: "/bin/sh",
            title: "exec: \(container.composeService ?? container.name)"
        )
    }

    private func openContainerCommand(
        _ subcommand: String, container: ContainerInfo, suffix: String = "", title: String
    ) {
        guard let shells, let dockerPath = toolServers?.dockerPath else { return }
        do {
            lastError = nil
            try shells.launch(
                cwd: NSHomeDirectory(),
                command: "\(dockerPath) \(subcommand) \(container.name) \(suffix)"
                    .trimmingCharacters(in: .whitespaces),
                title: title
            )
            showSelection()  // the new terminal is selected — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    var shellRows: [ShellRow] { shells?.store.rows ?? [] }

    /// The terminals every list, tab strip, split and count shows as a terminal: all but those an agent
    /// started in them turned into a session, whose row and tab are the session's.
    var visibleShellRows: [ShellRow] { TerminalAdoption.visible(shells: shellRows, sessions: sessions) }

    /// The project `session` works in, whose tabs, inbox and mods it has: its folder, or for a terminal the user
    /// started an agent in, the project that terminal was filed under. `treeProject(of:)` is where its row shows.
    func projectPath(of session: Session) -> String {
        TerminalFiling.project(forSession: session, filed: sidebarState.terminalProjects)
    }

    var swarms: [ProjectSwarm] { coordinator?.swarms ?? [] }

    func swarm(for cwd: String) -> ProjectSwarm? {
        let norm = ProjectPath.canonical(cwd)
        return swarms.first { $0.workspacePath == norm }
    }

    /// How long a read of a workspace's inbox is reused.
    private static let inboxCacheWindow: TimeInterval = 1.0

    /// Loads the inbox for a workspace root with a 1-second in-memory throttle
    /// to avoid redundant synchronous disk reads during SwiftUI view body evaluations.
    func inbox(for workspacePath: String) -> Inbox? {
        let norm = ProjectPath.canonical(workspacePath)
        let now = Date()
        if let last = lastInboxFetch[norm], now.timeIntervalSince(last) < Self.inboxCacheWindow {
            return cachedInboxes[norm]
        }
        let loaded = readInboxFromDisk(norm: norm)
        cachedInboxes[norm] = loaded
        lastInboxFetch[norm] = now
        return loaded
    }

    private func readInboxFromDisk(norm: String) -> Inbox? {
        do {
            return try InboxStore(workspaceRoot: norm).current()
        } catch {
            NSLog("[linkC] inbox for %@ could not be read — %@", norm, String(describing: error))
            return nil
        }
    }

    /// Loads the inbox of every active workspace ahead of the views, through the same throttle
    /// `inbox(for:)` applies: one whose read is still fresh is not read again.
    func refreshCachedInboxes() {
        var paths = Set<String>()
        for s in sessions {
            paths.insert(s.cwd)
        }
        for r in shellRows {
            paths.insert(ProjectPath.canonical(r.cwd))
        }
        for norm in paths {
            _ = inbox(for: norm)
        }
    }

    func sampleShells() async {
        shells?.sampleDirectories()
        shells?.sampleAgents()
        var shellAgents: [String: [AgentKind]] = [:]
        let projects = knownProjectPaths
        for row in visibleShellRows {
            if let agent = row.runningAgent {
                // The same resolution `currentProject` uses: a filed terminal counts toward the
                // project it is filed under, wherever its shell has `cd`'d to.
                let key = TerminalFiling.project(
                    forTerminal: row.id, cwd: row.cwd, filed: sidebarState.terminalProjects, projects: projects
                ) ?? ProjectTabs.standardized(row.cwd)
                shellAgents[key, default: []].append(agent)
            }
        }
        await coordinator?.sampleSwarms(additionalAgents: shellAgents)
        refreshCachedInboxes()
    }

    /// Dev terminals remembered from a previous run — relaunchable, never auto-started.
    var restorableShells: [RestorableShell] { shells?.restorables ?? [] }

    func restoreShell(_ shell: RestorableShell) {
        guard let shells else { return }
        do {
            lastError = nil
            let newRow = try shells.restore(shell)
            if let filedProject = sidebarState.terminalProjects[shell.id] {
                sidebarState.unfile(terminal: shell.id)
                sidebarState.file(terminal: newRow.id, under: filedProject)
            }
            recents?.record(shell.cwd)
            showSelection()  // the new terminal is selected — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    func forgetShell(_ shell: RestorableShell) { shells?.forget(shell) }

    /// What linkC can see running for a project, reduced to what the system map is compared
    /// against: the containers of a compose project rooted at this folder, and the services of a
    /// stack linkC already knows for it. Nothing here runs a process — it reads what the tool
    /// server service last found.
    func discoveredThings(in workspacePath: String) -> [DiscoveredThing] {
        let folder = ProjectPath.canonical(workspacePath)
        var things: [DiscoveredThing] = []
        var seen: Set<String> = []

        for project in toolServers?.projects ?? [] {
            guard let dir = project.workingDir,
                  ProjectPath.canonical(dir) == folder else { continue }
            for container in project.containers where container.state == .running {
                let name = container.composeService ?? container.name
                guard seen.insert(name.lowercased()).inserted else { continue }
                things.append(DiscoveredThing(
                    name: name, image: container.image,
                    detail: "container \(container.name) · \(container.image)"))
            }
        }

        for stack in toolServers?.knownStacks.stacks ?? []
        where ProjectPath.canonical(stack.workingDir) == folder {
            for service in stack.services {
                guard seen.insert(service.lowercased()).inserted else { continue }
                things.append(DiscoveredThing(
                    name: service, image: nil, detail: "compose service in \(stack.name)"))
            }
        }
        return things
    }

    /// One board model per board for the life of the app, so undo and unwritten edits survive
    /// switching tabs and projects.
    @ObservationIgnored private var boards: [BoardAddress: BoardModel] = [:]

    /// The model for `address`, made on first use. A detail board's ghosts are synced by its
    /// pane each time it appears, not here, since SwiftUI can call this for a view many times.
    func board(for address: BoardAddress) -> BoardModel {
        if let board = boards[address] { return board }
        let board = BoardModel(store: BoardMapStore(workspacePath: address.projectPath, board: address.slug))
        boards[address] = board
        return board
    }

    /// The project whose Board is showing, or nil when a terminal — or nothing — is.
    private(set) var boardProject: String?

    /// The project whose Split tab is showing, or nil. Written only by `showSplit`, `showSelection`,
    /// `showBoard`, `showApp`, `select(_:)`, `removeFromSplit`, `dissolveSplit`, `repairSplitSelection`
    /// and `goBack` — never by a view.
    private(set) var splitProject: String?
    /// The pane the user last went to in a split, which its row scrolls to. Asked for anew each time, since the
    /// pane can have the focus already and be scrolled out of sight.
    private var splitReveal: (project: String, reveal: SplitReveal)?
    /// The terminal whose own tab chip is being opened: it shows full-size, not in its split. Set
    /// only for the length of `select(_:)`'s focus.
    @ObservationIgnored private var fullSizeRequest: String?

    /// The torn-off window that is key, or nil when none is. Written only by `setKeyWindowItem(_:)`; see
    /// `keyWindowSessionId`.
    private(set) var keyWindowItem: TornOffItem?

    /// The window controller reports the key torn-off window from became-key, and nil from resign-key. The
    /// window that stops being key was on screen until now, so its terminal is marked seen first —
    /// straight away, not through `markOnScreenSeen()`'s `NSApp.isActive` gate: resign-key can arrive after
    /// the app has already deactivated.
    func setKeyWindowItem(_ item: TornOffItem?) {
        guard item != keyWindowItem else { return }
        markSeen(keyWindowSessionId, at: Date())
        keyWindowItem = item
    }

    /// Brings a torn-off window forward. Set by the window controller.
    @ObservationIgnored var onRaiseWindow: ((TornOffItem) -> Void)?
    /// Shows the menu-bar panel and gives it the keyboard. Set by the app delegate.
    @ObservationIgnored var onShowPanel: (() -> Void)?
    /// The menu-bar panel's frame in screen points, where a window opens beside it. Set by the panel's
    /// controller; nil when there is no panel to be beside.
    @ObservationIgnored var panelFrame: () -> CGRect? = { nil }

    /// The apps each project can open: its own `.linkc/app.json`, then the ones registered in
    /// Settings. Reads the manifest fresh (on a short TTL) each time it's asked, so an edit to
    /// app.json takes effect without a restart.
    let appCatalog = LinkCAppCatalog()
    /// Where every app process group linkC starts is recorded, so a crash or force quit of linkC
    /// itself doesn't leave one running forever — `stopLeftovers()` (called at start-up) is what
    /// cleans up after a previous run that never got to stop them normally.
    let appGroupLedger = LinkCAppGroupLedger.applicationSupport
    /// The app tab showing, or nil. Written only by `showApp` and `clearAppTab` below, and by
    /// `showBoard`/`showSelection` — never by a view.
    private(set) var appTab: AppTabRef?
    /// Which mod tab is showing, and in which project; nil when none is. Written only by `showModTab`, and
    /// cleared by every other `show…` like `appTab`. Whether the tab still exists is `modTab`'s answer.
    private(set) var modTabRef: ModTabRef?
    /// The project whose Browser tab is showing; nil when none is. Written only by `showBrowser`, and
    /// cleared by every other `show…` like `modTabRef`.
    private(set) var browserProject: String?
    /// The Browser tabs' repositories and Chromes.
    let browsers = BrowserTabs()

    struct ModTabRef: Equatable {
        let surfaceID: String
        let project: String
    }

    /// The mod tab showing: what its mod drew last. Nil when none is selected, or its mod is off or gone.
    var modTab: ModSurface? {
        guard let ref = modTabRef else { return nil }
        return modTabSurface(surfaceID: ref.surfaceID, in: ref.project)
    }

    /// What the mod tab with surface id `surfaceID` drew last, as `project` shows it; nil when its mod is off,
    /// gone, or not one that shows there.
    func modTabSurface(surfaceID: String, in project: String) -> ModSurface? {
        modHost?.surfaces.first { $0.kind == .tab && $0.id == surfaceID && $0.shows(in: project) }
    }

    /// The tabs the mods drew for `project`, as the tab strip and the split list them.
    func modTabEntries(in project: String) -> [(id: String, title: String)] {
        let split = sidebarState.split(for: ProjectTabs.standardized(project))?.members ?? []
        let open = Set(split.compactMap(ProjectTabs.modSurfaceID(fromTab:)) + [modTabRef?.surfaceID].compactMap { $0 })
        return (modHost?.listedTabs(project: project, open: open) ?? []).map { (ProjectTabs.modTabID(surfaceID: $0.id), $0.title) }
    }

    /// Whether linkC knows which mod tabs exist: its mods have loaded, or could not start. Until then a split's
    /// mod tab is not judged gone.
    var modTabsKnown: Bool {
        modHost?.hasLoaded ?? (modsError != nil)
    }
    /// Each open app tab's live process, keyed by the tab id — created and torn down by
    /// `AppModel+Apps.swift`.
    var appProcesses: [String: LinkCAppProcess] = [:]
    @ObservationIgnored var autoAppProject: String?
    /// Cached `WKWebView`s for running apps, keyed by tab id. Never observed: written only by
    /// `AppWebView.makeNSView`/`updateNSView`, which are `@ObservationIgnored` for exactly that
    /// reason.
    @ObservationIgnored var appWebViews: [String: CachedAppWebView] = [:]

    /// The project the tab strip belongs to: the Board's, or the open session's or terminal's folder.
    var currentProject: String? {
        if let boardProject { return boardProject }
        if let splitProject { return splitProject }
        if let appTab { return appTab.project }
        if let ref = modTabRef, modTab != nil { return ref.project }
        if let browserProject { return browserProject }
        return selectedId.flatMap(project(ofTerminal:))
    }

    /// The project whose tab strip terminal `id`, a session or a shell, is in; nil when it is neither.
    func project(ofTerminal id: String) -> String? {
        if let session = sessions.first(where: { $0.id == id }) { return projectPath(of: session) }
        if let shell = shellRows.first(where: { $0.id == id }) {
            return TerminalFiling.project(
                forTerminal: shell.id, cwd: shell.cwd, filed: sidebarState.terminalProjects, projects: knownProjectPaths
            ) ?? ProjectTabs.standardized(shell.cwd)
        }
        return nil
    }

    /// A tab's glyph: only for a session, or an agent in a terminal, that needs you, errs, or works. nil
    /// draws no glyph.
    func tabStatus(_ tabID: String) -> TUIStatus? {
        let glyph: TUIStatus
        if let session = sessions.first(where: { $0.id == tabID }) {
            let status = rowStatus(session)
            glyph = TUIGlyph.session(state: session.state, tone: status.tone, limited: status.isRateLimited)
        } else if let shell = shellRows.first(where: { $0.id == tabID }) {
            glyph = TUIGlyph.terminal(shell)
        } else {
            return nil
        }
        return glyph == .needsYou || glyph == .error || glyph == .working || glyph == .limited ? glyph : nil
    }

    /// Whether terminal `id` has an agent the user started in it running: it then reads as that agent.
    func terminalRunsAgent(_ id: String) -> Bool {
        shellRows.first { $0.id == id }?.runningAgent != nil
    }

    var projectTabs: [ProjectTab] {
        guard let project = currentProject else { return [] }
        return projectTabs(in: project)
    }

    /// The strip entries for an explicit project, also usable while closing the view that supplies `currentProject`.
    private func projectTabs(in project: String) -> [ProjectTab] {
        let canonicalProject = ProjectTabs.standardized(project)
        return ProjectTabs.tabs(
            project: canonicalProject, sessions: sessions, shells: visibleShellRows, filed: sidebarState.terminalProjects, titles: sessionTitles,
            openApps: sidebarState.openApps(in: canonicalProject),
            modTabs: modTabEntries(in: canonicalProject),
            browser: browsers.isAdded(in: canonicalProject),
            split: sidebarState.split(for: canonicalProject),
            boardAdded: preferences.isBoardAdded(to: canonicalProject),
            subagents: { usage.runningSubagents($0.id) })
    }

    /// The tab showing: the project's Board, the pane its split has the focus on, an app tab, or the selected session or
    /// terminal.
    var selectedTabID: String? {
        if let boardProject { return ProjectTabs.boardID(boardProject) }
        if let splitProject { return sidebarState.split(for: splitProject)?.focusedLive(in: splittableIDs(in: splitProject)) }
        if let appTab { return appTab.id }
        if let modTab { return ProjectTabs.modTabID(surfaceID: modTab.id) }
        if let browserProject { return ProjectTabs.browserID(canonical: browserProject) }
        return selectedId
    }

    /// The current board of each project: project path -> slug. A missing entry means the overview.
    var currentBoard: [String: String] = [:]

    func currentAddress(for path: String) -> BoardAddress {
        let key = ProjectTabs.standardized(path)
        return BoardAddress(projectPath: key, slug: currentBoard[key])
    }

    func showBoard(_ address: BoardAddress) {
        let project = ProjectTabs.standardized(address.projectPath)
        if let slug = address.slug {
            currentBoard[project] = slug
        } else {
            currentBoard.removeValue(forKey: project)
        }
        showBoard(project)
    }

    func showBoard(_ path: String) {
        recordNavigationVisit()
        boardProject = ProjectTabs.standardized(path)
        splitProject = nil
        appTab = nil
        modTabRef = nil
        browserProject = nil
        activeScreen = nil
        recordNavigationVisit()
    }

    /// Adds a project's Board tab from + and selects it, preserving any saved board file.
    func addBoard(to path: String) {
        preferences.setBoardAdded(true, to: path)
        showBoard(path)
    }

    /// Shows an app tab: picked from the strip's + menu, or a restored tab the user selected.
    /// Never starts it — starting only ever happens from a menu pick or a Start/Retry button.
    func showApp(_ ref: AppTabRef) {
        recordNavigationVisit()
        appTab = ref
        boardProject = nil
        splitProject = nil
        modTabRef = nil
        browserProject = nil
        activeScreen = nil
        recordNavigationVisit()
    }

    /// Shows a tab a mod added, in `project`.
    func showModTab(surfaceID: String, in project: String) {
        recordNavigationVisit()
        modTabRef = ModTabRef(surfaceID: surfaceID, project: ProjectTabs.standardized(project))
        browserProject = nil
        appTab = nil
        boardProject = nil
        splitProject = nil
        activeScreen = nil
        recordNavigationVisit()
    }

    /// Shows `project`'s Browser tab.
    func showBrowser(in project: String) {
        recordNavigationVisit()
        browserProject = ProjectTabs.standardized(project)
        modTabRef = nil
        appTab = nil
        boardProject = nil
        splitProject = nil
        activeScreen = nil
        recordNavigationVisit()
    }

    /// `closeApp` (AppModel+Apps.swift) can't write `appTab` itself — its setter is private to
    /// this file — so it calls here to clear it when the tab it just closed was the one showing.
    func clearAppTab(matching id: String) {
        if appTab?.id == id { appTab = nil }
    }

    /// A session or terminal was just selected — show it. Clears everything that could cover it:
    /// an open screen, another project's Board, or an open app tab (else the new one opens
    /// hidden underneath it). `opened` is what the user opened (a sidebar row, a notification, a
    /// screen's Open): a live member of an active split shows in that split, focused, unless its own
    /// tab chip asked for it full-size (`fullSizeRequest`). See `ProjectSplit.showing`.
    private func showSelection(opening opened: String? = nil) {
        recordNavigationVisit()
        let splits = storedSplits()
        let showing = ProjectSplit.showing(
            selected: selectedId, opened: opened, current: splitProject,
            fullSize: selectedId != nil && fullSizeRequest == selectedId,
            splits: splits, liveIDs: { self.splittableIDs(in: $0) })
        if let showing, let id = selectedId, let split = splits[showing] {
            // The split's focus follows whatever was selected.
            if split.focusing(id) != split { markOnScreenSeen() }
            sidebarState.setSplit(split.focusing(id), for: showing)
            if opened == id { revealInSplit(id, in: showing) }
        }
        if splitProject != showing { splitProject = showing }
        boardProject = nil
        appTab = nil
        modTabRef = nil
        browserProject = nil
        activeScreen = nil
        recordNavigationVisit()
        // What was opened lives in a window: the panel shows its note, and the window comes forward.
        if let opened, opened == selectedId, let window = host(of: opened) {
            raise(window, focusing: opened)
        }
    }

    /// What may sit in `project`'s split: its sessions, the shell terminals filed under it and the tabs its
    /// mods drew — exactly what its tab strip lists, less the Board and apps.
    func splittableIDs(in project: String) -> Set<String> {
        let tabs = ProjectTabs.tabs(project: project, sessions: sessions, shells: visibleShellRows,
                                    filed: sidebarState.terminalProjects, titles: [:],
                                    openApps: sidebarState.openApps(in: project), modTabs: modTabEntries(in: project), browser: browsers.isAdded(in: project),
                                    boardAdded: preferences.isBoardAdded(to: project))
        return Set(ProjectTabs.splittableIDs(tabs))
    }

    /// Whether split member `id` can be the selection: a terminal can, a mod tab cannot.
    nonisolated static func selectableInSplit(_ id: String) -> Bool {
        !ProjectTabs.isModTab(id) && !ProjectTabs.isBrowserTab(id) && !ProjectTabs.isAppTab(id)
    }

    /// Every project's stored split, by canonical project path.
    func storedSplits() -> [String: ProjectSplit] {
        Dictionary(uniqueKeysWithValues: sidebarState.projectsWithSplits.compactMap { project in
            sidebarState.split(for: project).map { (project, $0) }
        })
    }

    func liveSplitMembers(in project: String) -> [String] {
        sidebarState.split(for: project)?.liveMembers(in: splittableIDs(in: project)) ?? []
    }

    /// What the Split tab renders: the live members in reading order, the one with the keyboard, the live
    /// titles, and the layout and widths of the live members (the stored ones with any member that is not live left
    /// out). One tab-list build and one title resolve, however many panes there are.
    func splitPaneState(in project: String)
        -> (members: [String], focused: String?, titles: [String: String], layout: SizedSplit?) {
        guard let split = sidebarState.split(for: project) else { return ([], nil, [:], nil) }
        let live = splittableIDs(in: project)
        let shown = split.pruned(keeping: live)
        return (shown.members, shown.focused, sessionTitles, shown.layout.map { SizedSplit(tree: $0, columnWidth: shown.columnWidth) })
    }

    /// The member to select when `project`'s split shows: its focused pane, or the first terminal pane when
    /// the focus is on a mod tab. nil when no terminal pane is live.
    func splitSelectionTarget(in project: String) -> String? {
        sidebarState.split(for: project)?.selectionTarget(in: splittableIDs(in: project), selectable: Self.selectableInSplit)
    }

    func terminalSession(_ id: String) -> TerminalSession? {
        coordinator?.terminals.session(id: id)
    }

    /// A split pane's title: the tab strip's own, so the two never disagree. The live title (from
    /// `titles`, the live titles) first, then the session's stored one, then a shell terminal's, then a mod
    /// tab's, then the id.
    func splitPaneTitle(_ id: String, titles: [String: String]) -> String {
        titles[id] ?? sessions.first { $0.id == id }?.title ?? shellRows.first { $0.id == id }?.displayTitle
            ?? openAppRef(forTab: id)?.name
            ?? ProjectTabs.modSurfaceID(fromTab: id).flatMap { surfaceID in modHost?.surfaces.first { $0.id == surfaceID }?.title }
            ?? id
    }

    /// The state dot beside the pane's title, by the rule the sidebar's dots follow: a session's, or the
    /// agent's in a terminal one runs in. nil for a plain shell terminal, which has no state to show.
    func splitPaneDot(_ id: String) -> ProjectDot? {
        if let session = sessions.first(where: { $0.id == id }) {
            return SidebarModel.dot(status: rowStatus(session))
        }
        guard let shell = shellRows.first(where: { $0.id == id }), shell.runningAgent != nil else { return nil }
        return SidebarModel.dot(terminal: shell)
    }

    /// The context bar beside the pane's title: how full its session's context is, as its agent reports it,
    /// read from the once-a-second sample (`SidebarSignal`) whose change redraws the pane. nil for a shell
    /// terminal or mod tab, and for a session whose agent has not said.
    func splitPaneContext(_ id: String) -> ContextGauge? {
        ContextGauge(percent: sidebarSignal.signal.contextPercents[id])
    }

    /// Shows `project`'s Split tab, its focused live terminal selected (`splitSelectionTarget`); a split of mod
    /// tabs alone leaves the selection where it is. Does nothing when the project has no active split.
    func showSplit(_ project: String) {
        let key = ProjectTabs.standardized(project)
        guard liveSplitMembers(in: key).count >= 2 else { return }
        recordNavigationVisit()
        markOnScreenSeen()   // what was on screen, a non-member perhaps, is about to leave it
        splitProject = key   // before the focus below, so the selection callback keeps it
        if let target = splitSelectionTarget(in: key) { focus(target) }
        if let pane = splitPaneState(in: key).focused { revealInSplit(pane, in: key) }
        boardProject = nil
        appTab = nil
        modTabRef = nil
        browserProject = nil
        activeScreen = nil
        recordNavigationVisit()
    }

    /// Shows `project`'s split with the focus on its pane `id`, as a click on that pane's tab asks. A split in a window
    /// comes to the front.
    func showSplit(_ project: String, focusing id: String) {
        let key = ProjectTabs.standardized(project)
        guard let split = sidebarState.split(for: key), split.members.contains(id) else { return }
        if splitProject != key || activeScreen != nil {
            recordNavigationVisit()
            // The history gets `id`, not the terminal selected on the way to a pane that is none.
            let wasNavigating = isNavigatingHistory
            isNavigatingHistory = true
            defer { isNavigatingHistory = wasNavigating }
            markOnScreenSeen()
            // Before the split shows, so that no other pane of it is taken for the one the user opened.
            if Self.selectableInSplit(id) { sidebarState.setSplit(split.focusing(id), for: key) }
            showSplit(key)
        }
        pickSplitPane(id, in: key)
        raise(.split(key), focusing: id)
    }

    /// Has the row of `project`'s split scroll to pane `id`, if it is out of sight.
    func revealInSplit(_ id: String, in project: String) {
        splitReveal = (ProjectTabs.standardized(project), SplitReveal(pane: id, serial: (splitReveal?.reveal.serial ?? 0) + 1))
    }

    /// The pane `project`'s split was last asked to show; nil when another project's was asked since.
    func splitReveal(in project: String) -> SplitReveal? {
        splitReveal.flatMap { $0.project == ProjectTabs.standardized(project) ? $0.reveal : nil }
    }

    /// Whether `key` (a standardized project path) is the grid the panel itself shows. A split in a torn-off
    /// window is not, even when it is also `splitProject`: the panel keeps that route and shows a note, and
    /// nothing done in the window may move the panel's selection or screen.
    private func isPanelGrid(_ key: String) -> Bool {
        key == splitProject && !tornOff.contains(.split(key))
    }

    /// A pane in `project`'s split got the keyboard (a click inside it, or a pane taking it over
    /// when the focused one ended): remember it as the split's focus. In the split the panel is showing,
    /// it is also selected, keeping the grid on screen. Only the selection moves, as
    /// `repairSplitSelection()` moves it: this also runs for a pane that took the keyboard by itself, so
    /// it never activates the app. The user's own click goes on to `pickSplitPane(_:in:)`.
    /// A split in a torn-off window leaves the panel's selection alone. `project` is standardized here,
    /// like in every split operation below, so it compares with `splitProject` and the windows' keys.
    func focusInSplit(_ id: String, in project: String) {
        let key = ProjectTabs.standardized(project)
        guard let split = sidebarState.split(for: key), split.members.contains(id) else { return }
        let next = split.focusing(id)
        // The pane a key window shows is about to change; the panel's own change is marked by the selection.
        if next != split { markOnScreenSeen() }
        // A mod tab takes the split's focus but never the selection, which stays on a terminal pane.
        if isPanelGrid(key), selectedId != id, Self.selectableInSplit(id) { coordinator?.terminals.select(id) }
        sidebarState.setSplit(next, for: key)
    }

    /// The user clicked a pane: it is opened as a tab is (`focus(_:)`), so an agent waiting on them
    /// reads as seen. `showSelection()` keeps the grid and moves its focus.
    /// In a torn-off window the panel's selection stays: the pane takes the split's focus and is
    /// acknowledged, nothing more.
    func pickSplitPane(_ id: String, in project: String) {
        let key = ProjectTabs.standardized(project)
        guard sidebarState.split(for: key)?.members.contains(id) == true else { return }
        defer { recordNavigationVisit() }
        revealInSplit(id, in: key)
        if isPanelGrid(key), Self.selectableInSplit(id) {
            focus(id)
        } else {
            focusInSplit(id, in: key)
            coordinator?.acknowledgeSession(id)
        }
    }

    /// A click on a pane's title row, in the grid `grid` draws (a torn-off window's item, nil for the
    /// panel): the pane gets the keyboard, as a click inside its terminal gives it. A pane whose terminal
    /// lives in another host shows a note in this grid, and its live view is not here to take the keyboard.
    func clickSplitPane(_ id: String, in project: String, grid: TornOffItem?) {
        pickSplitPane(id, in: project)
        guard host(of: id) == grid, let view = terminalSession(id)?.terminalView else { return }
        view.window?.makeFirstResponder(view)
    }

    /// The user let go of a divider in `project`'s split, or double-clicked one: the split keeps the sizes
    /// of `shown`, the layout on screen resized. A layout made before the one on screen changed shape (a
    /// pane ended mid-drag) fits nothing on screen; it is not stored, and that is logged.
    func resizeSplit(_ shown: SizedSplit, in project: String) {
        let key = ProjectTabs.standardized(project)
        guard let split = sidebarState.split(for: key) else {
            NSLog("[linkC] pane sizes not stored: %@ has no split now", key)
            return
        }
        guard let next = split.resized(shown, liveIDs: splittableIDs(in: key)) else {
            NSLog("[linkC] pane sizes for panes %@ not stored: %@'s split shows another layout now",
                  shown.tree.leaves.joined(separator: ","), key)
            return
        }
        sidebarState.setSplit(next, for: key)
    }

    /// Takes `id` out of `project`'s split; the session keeps running. Fewer than two
    /// panes left forgets the split; fewer than two live ones (one just ended) only ends the grid
    /// until the next prune forgets it. Whatever pane is left shows on its own. A split in a torn-off
    /// window changes only the stored split: the panel's selection stays, and the window closes if the
    /// split is no longer active.
    func removeFromSplit(_ id: String, in project: String) {
        let key = ProjectTabs.standardized(project)
        guard let split = sidebarState.split(for: key) else { return }
        markOnScreenSeen()   // the pane leaving the grid was on screen until now
        let next = split.removing(id)
        if next.isViable {
            sidebarState.setSplit(next, for: key)
        } else {
            sidebarState.clearSplit(for: key)
        }
        defer { pruneTornOff() }
        guard isPanelGrid(key) else {
            // The prune closes the window of a split that is no longer active; the panel's route leaves it
            // now too, rather than showing its placeholder until the next repair.
            if splitProject == key, !next.isActive(liveIDs: splittableIDs(in: key)) { splitProject = nil }
            return
        }
        let repair = next.repair(selected: selectedId, liveIDs: splittableIDs(in: key), selectable: Self.selectableInSplit)
        // Focus first, while the grid still covers whatever the selection fell back to: cleared first,
        // the fallback would read as on screen and be marked seen as the selection leaves it.
        if let target = repair.select { focus(target) }
        if !repair.keepsGrid { splitProject = nil }
    }

    /// `id` dragged onto `edge` of the terminal `target` in `project`: starts the project's
    /// split if `target` isn't in one, else adds `id` to it or moves it within, then shows the split.
    /// A terminal that isn't one of the project's, a ninth pane, or a drop outside a split that is showing is
    /// refused and the hint bar says why.
    /// A terminal dropped on itself does nothing. A split in a torn-off window is stored but not
    /// shown: the window already shows it, and the panel's selection stays.
    func dropTerminal(_ id: String, onto target: String, edge: SplitEdge, in project: String) {
        place(id, in: ProjectTabs.standardized(project)) { split, splittable in
            try ProjectSplit.dropping(id, onto: target, edge: edge, into: split, splittable: splittable)
        }
    }

    /// Opens `id`, a tab or sidebar row of `project`, at the right end of the project's split, or beside the
    /// tab on screen when there is none (`ProjectSplit.opening`). A split in a window comes to the front.
    func openBeside(_ id: String, in project: String) {
        let key = ProjectTabs.standardized(project)
        let onScreen = tabToOpenBeside(in: key)
        place(id, in: key) { split, splittable in
            try ProjectSplit.opening(id, beside: onScreen, into: split, splittable: splittable)
        }
        if sidebarState.split(for: key)?.members.contains(id) == true { raise(.split(key), focusing: id) }
    }

    /// Whether `id`'s menu in `project` offers `openBeside(_:in:)`.
    func offersOpenBeside(_ id: String, in project: String) -> Bool {
        let key = ProjectTabs.standardized(project)
        return ProjectSplit.offersBeside(id, onScreen: tabToOpenBeside(in: key), in: sidebarState.split(for: key),
                                         splittable: splittableIDs(in: key))
    }

    /// The tab showing when it is one of `key`'s, a standardized project path. nil while `key`'s split is in a
    /// window: joining it there would take that tab out of the panel, where the user sees it.
    private func tabToOpenBeside(in key: String) -> String? {
        guard !tornOff.contains(.split(key)) else { return nil }
        return currentProject.map(ProjectTabs.standardized) == key ? selectedTabID : nil
    }

    /// Stores the split `make` gives for `key` now that `id` has a place in it, and shows it scrolled to `id`.
    /// The hint bar says why when `make` refuses.
    private func place(_ id: String, in key: String,
                       _ make: (ProjectSplit?, Set<String>) throws -> ProjectSplit) {
        do {
            var next = try make(sidebarState.split(for: key), splittableIDs(in: key))
            lastError = nil
            // The drop can move the dropped terminal into a window and change the pane a key window
            // shows: whatever is on screen now was seen until this store.
            markOnScreenSeen()
            let inWindow = tornOff.contains(.split(key))
            // Only a terminal takes the keyboard: beside a pane of another kind, the one that has it keeps it.
            if !inWindow, !Self.selectableInSplit(id), let selectedId { next = next.focusing(selectedId) }
            sidebarState.setSplit(next, for: key)
            if !inWindow { showSplit(key) }
            revealInSplit(id, in: key)
        } catch ProjectSplit.Refusal.onItself {
            return
        } catch ProjectSplit.Refusal.notSplittable {
            lastError = "That isn't one of this project's running terminals or mod tabs, so it can't join this group."
        } catch ProjectSplit.Refusal.splitAlreadyShowing {
            lastError = "This project already has a group — drop onto one of its panes, or right-click one of its tabs and choose Ungroup first."
        } catch ProjectSplit.Refusal.nothingBeside {
            lastError = "Open one of this project's tabs first, then open another beside it."
        } catch ProjectSplit.Refusal.full {
            lastError = "The group is full — it holds at most \(SplitLayout.maxPanes) panes."
        } catch {
            lastError = "Couldn't group: \(error)"
        }
    }

    /// Forgets `project`'s split — the user ungrouped its tabs. The selected pane stays, shown on its own.
    func dissolveSplit(_ project: String) {
        let key = ProjectTabs.standardized(project)
        let split = sidebarState.split(for: key)
        markOnScreenSeen()   // a window showing the split closes with it
        sidebarState.clearSplit(for: key)
        pruneTornOff()
        guard splitProject == key else { return }
        // Focus first, while the grid still covers a fallback selection, so it isn't marked seen.
        if let target = split?.repair(selected: selectedId, liveIDs: splittableIDs(in: key), selectable: Self.selectableInSplit).select {
            focus(target)
        }
        splitProject = nil
    }

    /// Keeps a showing split's selection on its own panes. A pane that ends hands the selection to
    /// whatever terminal the manager falls back on, which the grid does not show: select a live pane
    /// instead, and end the grid once fewer than two are live. The stored split stays until
    /// `sampleSidebar()`'s pruning forgets the member (or the split). Runs from the 1 Hz tick
    /// and after a close, never on a user's behalf, so it moves the selection without `focus(_:)`'s
    /// side effects (activating the app, adopting a worker).
    func repairSplitSelection() {
        guard let project = splitProject else { return }
        let split = sidebarState.split(for: project) ?? ProjectSplit()
        let repair = split.repair(selected: selectedId, liveIDs: splittableIDs(in: project), selectable: Self.selectableInSplit)
        // Select before the grid goes, so the terminal being left is judged as hidden, not seen.
        if let target = repair.select {
            coordinator?.terminals.select(target)
            if repair.keepsGrid { sidebarState.setSplit(split.focusing(target), for: project) }
        }
        if !repair.keepsGrid { splitProject = nil }
    }

    func select(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        select(tab, in: project)
    }

    /// Shows a tab of the split by itself, full-size. The split keeps it.
    func showAlone(_ tab: ProjectTab) {
        guard let project = currentProject else { return }
        select(tab, in: project, alone: true)
    }

    /// Selects `tab` as part of `project`, the one it belongs to, without asking which project is current. A tab of
    /// the project's split shows the split, unless it is wanted `alone`.
    private func select(_ tab: ProjectTab, in project: String, alone: Bool = false) {
        recordNavigationVisit()
        readingAgent = nil
        if tab.isGrouped, !alone { return showSplit(project, focusing: tab.id) }
        switch tab.kind {
        case .board:
            showBoard(project)
        case .agent, .terminal:
            // Say that it is wanted full-size, or the selection would open the split it is in.
            splitProject = nil
            fullSizeRequest = tab.id
            defer { fullSizeRequest = nil }
            focus(tab.id)
        case .app:
            guard let ref = openAppRef(forTab: tab.id, in: project) else { return }
            showApp(ref)
        case .mod:
            guard let surfaceID = ProjectTabs.modSurfaceID(fromTab: tab.id) else { return }
            showModTab(surfaceID: surfaceID, in: project)
        case .browser:
            showBrowser(in: project)
        }
    }

    /// Closes the tab. Closing the Board only removes it from the strip; its file stays on disk.
    func close(_ tab: ProjectTab) {
        let project = currentProject
        switch tab.kind {
        case .board:
            guard let project else { return }
            closedPanelUndoStack.append(.board(project: project))
            moveOff(tab, in: project)
            preferences.setBoardAdded(false, to: project)
            // Nothing was left to move to: the Board no longer has a tab to show in.
            if boardProject == ProjectTabs.standardized(project) { boardProject = nil }
        case .agent:
            closedPanelUndoStack.append(.agent(id: tab.id))
            if let project { moveOff(tab, in: project) }
            stop(tab.id)
        case .terminal:
            closedPanelUndoStack.append(.terminal(id: tab.id))
            if let project { moveOff(tab, in: project) }
            stopShell(tab.id)
        case .app:
            if let project { moveOff(tab, in: project) }
            closeApp(tab)
        case .mod: return
        case .browser:
            guard let project else { return }
            closedPanelUndoStack.append(.browser(project: project))
            moveOff(tab, in: project)
            closeBrowser(in: project)
            // Nothing was left to move to: the Browser no longer has a tab to show in.
            if browserProject == ProjectTabs.standardized(project) { browserProject = nil }
        }
        repairSplitSelection()
    }

    /// Moves the panel off `tab`, about to close, to the project's replacement tab while `tab` still exists.
    /// Removing the terminal the manager has selected would make it select its last session, in whichever
    /// project that is: never drawn, but `select(_:in:)` would then record it in the navigation history and
    /// the selection change would mark its unseen attention seen. The split code selects first for the same
    /// reason ("so it isn't marked seen").
    private func moveOff(_ tab: ProjectTab, in project: String) {
        // A split stays, showing its other panes: `repairSplitSelection()` selects one.
        let showing = splitProject == nil && selectedTabID == tab.id
        guard showing || selectedId == tab.id else { return }
        // With no other tab in the project there is deliberately nowhere to keep the panel.
        guard let replacement = ProjectTabs.replacement(
            afterClosing: tab.id, in: projectTabs(in: project), selected: selectedId) else { return }
        if showing { select(replacement, in: project) }
        // A replacement that is not a terminal (the Board, an app) leaves the closing terminal selected
        // underneath it: clear that, or removing it still falls through to another project's session.
        if selectedId == tab.id { coordinator?.terminals.deselect() }
    }

    /// Keep the Tool servers screen and the Board's discovered things honest while the panel
    /// shows: docker state changes out-of-band, so poll gently — and only when docker exists at all.
    private func refreshServers() {
        guard let toolServers, toolServers.dockerPath != nil else { return }
        Task { await toolServers.refresh() }
    }

    /// A fresh build waiting in dist — nil when current, or when running straight from
    /// dist (no `LinkCSourceDist` stamp, so dev runs never nag).
    private(set) var updateAvailable: UpdateInfo?
    /// Set the moment Install & restart is tapped: the quit warning steps aside (the tap
    /// IS the consent) and the detached swap helper takes over.
    private(set) var updateInProgress = false

    private func checkForUpdate() {
        guard let dist = Bundle.main.object(forInfoDictionaryKey: "LinkCSourceDist") as? String,
              let own = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return }
        updateAvailable = UpdateCheck.available(ownBuild: own, distBundle: URL(fileURLWithPath: dist))
    }

    /// Swap in the fresh build: a detached helper waits for this process to exit, copies
    /// the dist bundle over the installed one, and relaunches it. Sessions become restorable
    /// sessions, in `+ new` > Restore earlier — same as any quit.
    func installUpdate() {
        guard let dist = Bundle.main.object(forInfoDictionaryKey: "LinkCSourceDist") as? String else { return }
        shells?.prepareForShutdown()
        coordinator?.prepareForShutdown(selectedId: selectedId)
        let script = UpdateSwap.script(
            pid: ProcessInfo.processInfo.processIdentifier,
            distPath: dist,
            installPath: Bundle.main.bundlePath
        )
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-update-\(UUID().uuidString).sh")
        do {
            lastError = nil
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [scriptURL.path]
            try process.run()
            updateInProgress = true
            NSApplication.shared.terminate(nil)
        } catch {
            lastError = "Couldn't start the update: \(error.localizedDescription)"
        }
    }

    func newTerminal(in project: String) {
        guard let shells else { return }
        do {
            lastError = nil
            let row = try shells.launch(cwd: project)
            sidebarState.file(terminal: row.id, under: project)
            showSelection() // the new terminal is selected by launch — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Open a new dev terminal: pick a folder, get your login shell there.
    func newShellTerminal() {
        guard let shells else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Terminal"
        panel.message = "Choose a folder to open a terminal in"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            lastError = nil
            try shells.launch(cwd: url.path)
            recents?.record(url.path)
            showSelection()  // the new terminal is selected — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stopShell(_ id: String) { shells?.stop(id) }
    func dismissShell(_ id: String) {
        shells?.dismiss(id)
        sidebarState.unfile(terminal: id)
    }

    func relaunchShell(_ row: ShellRow) {
        guard let shells else { return }
        do {
            lastError = nil
            let newRow = try shells.relaunch(row)
            if let filedProject = sidebarState.terminalProjects[row.id] {
                sidebarState.unfile(terminal: row.id)
                sidebarState.file(terminal: newRow.id, under: filedProject)
            }
            recents?.record(row.cwd)
            showSelection()  // the new terminal is selected — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Usage

    /// The session's agents worth showing: see `UsageTracker.visibleAgents`.
    func visibleAgents(_ id: String) -> [AgentRun] { usage.visibleAgents(id) }

    /// "142k · ~$1.87" for the open session's chrome; dollars dropped when any of the
    /// session's models is missing from the pricing table (never guess).
    var selectedUsageLabel: String? {
        guard let id = selectedId, let s = usage.sessionUsage(id) else { return nil }
        let tokens = UsageFormat.tokens(s.totalTokens)
        guard !s.hasUnpricedTokens else { return tokens }
        return "\(tokens) · \(UsageFormat.dollars(s.cost))"
    }

    private func runRefreshes(_ due: [PanelRefresh]) {
        for refresh in due {
            switch refresh {
            case .sessions:
                usage.refreshAllSessions()
            case .servers:
                refreshServers()
            case .updateCheck:
                checkForUpdate()
            case .codexUsage:
                refreshCodexUsage()
            case .agyUsage:
                refreshUsage(of: .agy) {
                    let executable = AgentDescriptor.resolveExecutable(for: .agy)
                    return await Self.onDispatchThread { AgyUsageReader(executable: executable).read() }
                }
            case .dshUsage:
                refreshUsage(of: .dsh) {
                    await OpenRouterUsageReader(
                        envFile: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/.env")
                    ).read()
                }
            }
        }
    }

    /// Every session and terminal with a process, by its project and its title.
    private var sessionProcesses: [String: (title: String, process: pid_t)] {
        let titles = sessionTitles
        return (coordinator?.terminals.sessions ?? []).reduce(into: [:]) { found, terminal in
            guard terminal.processId > 0 else { return }
            let folder = sessions.first { $0.id == terminal.id }.map(projectPath) ?? shellRows.first { $0.id == terminal.id }?.cwd
            let project = folder.map { URL(fileURLWithPath: $0).lastPathComponent + " · " } ?? ""
            found[terminal.id] = (project + splitPaneTitle(terminal.id, titles: titles), terminal.processId)
        }
    }

    /// The system bar's readings run while the panel shows and its switch is on, and not otherwise.
    private func updateSystemMonitor() {
        systemMonitor.sessions = { [weak self] in self?.sessionProcesses ?? [:] }
        systemMonitor.setRunning(panelVisible && preferences.showsSystemBar)
    }

    /// Starts and stops them as the switch in Settings changes, and arms itself again.
    func trackSystemBarSwitch() {
        withObservationTracking {
            _ = preferences.showsSystemBar
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateSystemMonitor()
                self?.trackSystemBarSwitch()
            }
        }
    }

    private func updateUsageTimer() {
        if panelVisible, usageTimer == nil {
            // Showing the panel now runs only what has gone stale, and the first show runs everything.
            runRefreshes(refreshSchedule.takeDue(at: Date()))
            usageTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.runRefreshes(self.refreshSchedule.takeDue(at: Date()))
                }
            }
        } else if !panelVisible {
            usageTimer?.invalidate()
            usageTimer = nil
        }
    }

    func shutdown() {
        discord?.shutdown()
        navigationKey.stop()
        vimArrowKey.stop()
        modHost?.stop()
        LinkCAppProcess.stopAll(Array(appProcesses.values))
        appProcesses = [:]
        // Terminals are only sampled while the panel is visible or a torn-off window is open, so one that
        // changed folder or agent since then would be remembered as it was. Take the last look before
        // the snapshot below.
        shells?.sampleDirectories()
        shells?.sampleAgents()
        // Boards, sessions and shells all flush together — a quit within the Board's 600 ms
        // settle must not lose the edit, and the restore keys must not go stale. Safe to run
        // again on top of `applicationDidResignActive`'s own flush: every part of it is a
        // re-writable snapshot, not a one-shot.
        flushStateToDisk()
        coordinator?.shutdown()
    }

    func newSession(agent: AgentKind, mode: LaunchMode) {
        guard let coordinator else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        let name = agent.displayName
        switch mode {
        case .new:
            panel.prompt = "Start"
            panel.message = "Choose a folder to start a new \(name) session in"
        case .continueLast:
            panel.prompt = "Continue"
            panel.message = "Choose a folder — continues its most recent \(name) session"
        case .resume:
            panel.prompt = "Resume"
            panel.message = "Choose a folder — then pick a past \(name) session to resume in the terminal"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            lastError = nil
            try coordinator.newSession(cwd: url.path, agent: agent, mode: mode)
            showSelection()  // the new session is selected — show it
            recents?.record(url.path)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Which screen is open over the right pane, if any. While set, it is what the right pane
    /// shows, layered over any selected terminal. Anything that selects a session selects first
    /// and clears this second, so the session being left is judged by what was really on screen.
    var activeScreen: PanelScreen? {
        willSet {
            // A screen opening over the terminal (or closing) moves what is on screen.
            if newValue != activeScreen {
                recordNavigationVisit()
                markOnScreenSeen()
            }
        }
        didSet {
            // Leaving a screen goes back to what it covered.
            if oldValue != activeScreen { recordNavigationVisit(activeScreen == nil ? .back : nil) }
        }
    }

    /// Open a screen from the sidebar. The selection stays put — screens layer over an open
    /// terminal, so closing the screen lands the user exactly where they were.
    func open(_ screen: PanelScreen) {
        activeScreen = screen
    }

    /// Opens Settings on `category`, as a "Settings > X" link or the menu's Mods does.
    func openSettings(_ category: SettingsCategory) {
        preferences.settingsCategory = category
        activeScreen = .settings
    }

    /// Back peels one layer: closes onto whatever was under it (the open terminal, or the
    /// launcher); the terminal closes onto the launcher, or onto the sidebar in a narrow panel.
    func goBack() {
        recordNavigationVisit()
        if activeScreen != nil {
            activeScreen = nil
        } else if boardProject != nil {
            boardProject = nil
            coordinator?.terminals.deselect()
        } else if appTab != nil {
            appTab = nil
            coordinator?.terminals.deselect()
        } else if modTabRef != nil {
            modTabRef = nil
            browserProject = nil
            coordinator?.terminals.deselect()
        } else if browserProject != nil {
            browserProject = nil
            coordinator?.terminals.deselect()
        } else if splitProject != nil {
            splitProject = nil
            coordinator?.terminals.deselect()
        } else {
            coordinator?.terminals.deselect()
        }
        recordNavigationVisit(.back)
    }

    /// Focusing a session always wins over an open screen. Select first, then close the screen:
    /// the session being left is judged by what was really on screen (a screen covered it).
    /// `focusSession`'s `onSessionFocused` callback (wired in `start()`) does the clearing — and
    /// opens the split holding `id`, when there is one — so a notification click gets the same
    /// treatment without going through this method at all.
    func focus(_ id: String) {
        readingAgent = nil
        coordinator?.focusSession(id)
    }

    /// Shows a session as its own tab even when it belongs to a saved split.
    func showSessionFullSize(_ id: String) {
        recordNavigationVisit()
        splitProject = nil
        fullSizeRequest = id
        defer { fullSizeRequest = nil }
        focus(id)
        recordNavigationVisit()
    }

    /// A `linkc://session/<id>` link followed from outside (`open linkc://session/<id>`): select that
    /// session as its tab would. A link to a session that is no longer live says so. Called once
    /// start-up has finished (`AppDelegate` holds links that arrive before), so a session start-up
    /// brought back is found; the caller then shows the panel.
    func openLink(_ url: URL) {
        guard let id = SessionLink.sessionId(in: url) else {
            NSLog("[linkC] %@ is not a link linkC opens", url.absoluteString)
            return
        }
        // Only a failed start-up leaves no coordinator, and the panel already says why.
        guard let coordinator else {
            NSLog("[linkC] the link to session %@ came while linkC could not start", id)
            return
        }
        guard coordinator.store.session(id: id) != nil else {
            NSLog("[linkC] the link to session %@ names no live session", id)
            lastError = "That session has ended."
            return
        }
        focus(id)
    }
    func stop(_ id: String) { coordinator?.stopSession(id) }

    /// Whether the session's agent can be restarted on its conversation, for its menu.
    func restartState(_ id: String) -> SessionRestart {
        coordinator?.restartState(of: id) ?? .unavailable("linkC is not running")
    }

    /// Stops the session's agent and starts it again on the same conversation. Surfaces failures in lastError.
    func restart(_ id: String, interrupting: Bool = false) {
        guard let coordinator else { return }
        lastError = nil
        Task {
            do {
                try await coordinator.restart(sessionId: id, interrupting: interrupting)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// Hand off an existing session's context to a new session of `agent`. Surfaces failures in lastError.
    func handoff(from sessionId: String, to agent: AgentKind, tier: ModelTier? = nil, model: String? = nil) {
        guard let coordinator else { return }
        do {
            lastError = nil
            let newSession = try coordinator.handoff(from: sessionId, to: agent, tier: tier, model: model)
            focus(newSession.id)
            showSelection()
            recents?.record(newSession.cwd)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Resume a previous session as a fresh live one. Surfaces failures inline (fail loud).
    func restore(_ r: RestorableSession, as agent: AgentKind? = nil) {
        guard let coordinator else { return }
        do {
            lastError = nil
            try coordinator.restore(r, as: agent)
            showSelection()  // the new session is selected — show it
            recents?.record(r.cwd)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Restore every previous session. Any failures are collected and surfaced inline.
    func restoreAll() {
        guard let coordinator else { return }
        do {
            lastError = nil
            try coordinator.restoreAll()
            showSelection()  // the new session is selected — show it
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Forget a previous session (the user dismissed its row).
    func dismiss(_ r: RestorableSession) { coordinator?.dismiss(r) }

    /// The last `lines` rows of `id`'s live terminal output, for the Terminals screen's preview.
    /// "" when the session has no terminal yet (never started).
    func recentOutput(_ id: String, lines: Int) -> String {
        coordinator?.terminals.session(id: id)?.recentOutput(lines: lines) ?? ""
    }
}
