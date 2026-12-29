import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LinkCKit

/// The strip above the right pane, tabs as words: the project's optional Board, then a tab per session, those of
/// its split together in a box, then +, and the selected session's line on the right. ⌘1–⌘9 pick a
/// tab, ⌃Tab cycles and ⌘K opens the prompt block below, through a local key monitor that exists only
/// while the strip does.
struct ProjectTabStrip: View {
    let model: AppModel
    let onBack: (() -> Void)?
    /// Shows the left column again; nil while it is showing. Draws `»` at the far left.
    let onExpandLeft: (() -> Void)?

    @State private var confirming: ProjectTab?
    @State private var confirmingBrowser: (tab: ProjectTab, agents: Int)?
    @State private var keys = TabKeys()

    var body: some View {
        let runs = ProjectTabs.runs(model.projectTabs)
        let selected = model.selectedTabID
        HStack(alignment: .center, spacing: 0) {
            if let onBack {
                TUITextButton(label: "«", help: "Back", action: onBack)
            } else if let onExpandLeft {
                TUITextButton(label: "»", help: ProjectListShortcut.showHelp, action: onExpandLeft)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(runs, id: \.[0].id) { run in
                        if run[0].isGrouped {
                            TabGroupBox(isShowing: model.splitProject != nil) {
                                ForEach(run) { chip($0, selected: selected) }
                            }
                        } else {
                            chip(run[0], selected: selected)
                        }
                    }
                    Menu {
                        ForEach(model.preferences.agentModels.enabledPeers, id: \.self) { kind in
                            Button("Add \(kind.displayName)") {
                                if let project = model.currentProject { model.spawnTeammate(in: project, agent: kind) }
                            }
                        }
                        Divider()
                        Button("New terminal") {
                            if let project = model.currentProject { model.newTerminal(in: project) }
                        }
                        BrowserMenuItem(model: model)
                        if let project = model.currentProject {
                            if !model.preferences.isBoardAdded(to: project) {
                                Button("Board") { model.addBoard(to: project) }
                            }
                            AppsMenuSection(model: model, project: project)
                        }
                    } label: {
                        Text(" + ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Add to this project")
                }
                .background(WindowDragHandle())
            }
            // A split pane dragged by its title row and dropped here leaves the split; anything else is
            // declined, so a drag that means nothing here is left to whatever else would take it.
            .dropDestination(for: LinkCTerminalDrag.self) { items, _ in
                guard let project = model.splitProject, let drag = items.first, drag.fromPane,
                      model.liveSplitMembers(in: project).contains(drag.id) else { return false }
                model.removeFromSplit(drag.id, in: project)
                return true
            }
            Spacer(minLength: 8)
            TabRowHeader(model: model)
        }
        .frame(height: 36)
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .background(WindowDragHandle().ignoresSafeArea(edges: .top))
        .background(alignment: .bottom) { Hairline(axis: .horizontal) }
        .background(WindowReader { keys.window = $0 })
        .onAppear {
            keys.onCommand = handle
            keys.start()
        }
        .onDisappear { keys.stop() }
        .task(id: model.currentProject) {
            guard let project = model.currentProject else { return }
            await model.browsers.projectShown(ProjectTabs.standardized(project)) { model.surface(error: $0) }
        }
        .confirmationDialog(
            "Close the browser? \(confirmingBrowser?.agents ?? 0) agents are using it.",
            isPresented: Binding(get: { confirmingBrowser != nil }, set: { if !$0 { confirmingBrowser = nil } }),
            presenting: confirmingBrowser
        ) { pending in
            Button("Close", role: .destructive) { model.close(pending.tab) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Their open tabs close with it.")
        }
        .confirmationDialog(
            "Stop \(confirming?.title ?? "this session")?",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { tab in
            Button("Stop", role: .destructive) { model.close(tab) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It's still working.")
        }
    }

    private func chip(_ tab: ProjectTab, selected: String?) -> TabChip {
        TabChip(tab: tab, status: model.tabStatus(tab.id),
                showsShellMark: tab.kind == .terminal && !model.terminalRunsAgent(tab.id),
                isSelected: tab.id == selected,
                underlines: !tab.isGrouped || model.splitProject == nil,
                menu: model.currentProject.map { TabMenuItems(model: model, tab: tab, project: $0) },
                windowActions: windowActions(for: tab),
                onSelect: { model.select(tab) },
                onClose: tab.kind == .mod ? nil : { requestClose(tab) })
    }

    /// A session at work, in its own turn or through its subagents, asks first; an idle one closes at once.
    private func requestClose(_ tab: ProjectTab) {
        if tab.kind == .browser, let project = model.currentProject {
            let agents = model.browserAgentCount(in: project)
            if agents > 0 {
                confirmingBrowser = (tab, agents)
            } else {
                model.close(tab)
            }
        } else if tab.isWorking {
            confirming = tab
        } else {
            model.close(tab)
        }
    }

    /// What a chip can open in its own window (`ProjectTabs.windowItem`); nil for the Board, apps and mod
    /// tabs. The closures run later, from AppKit.
    private func windowActions(for tab: ProjectTab) -> TabChip.WindowActions? {
        guard let project = model.currentProject,
              let item = ProjectTabs.windowItem(for: tab, in: ProjectTabs.standardized(project)) else { return nil }
        return TabChip.WindowActions(
            isTornOff: model.tornOff.contains(item),
            tearOff: { [weak model] point in model?.tearOff(item, at: point) },
            bringBack: { [weak model] in model?.bringBack(item) })
    }

    private func handle(_ command: TabCommand) {
        let tabs = model.projectTabs
        switch command {
        case .select(let digit):
            if let tab = ProjectTabs.tab(forDigit: digit, in: tabs) { model.select(tab) }
        case .next, .previous:
            if let tab = ProjectTabs.cycle(from: model.selectedTabID, in: tabs, backwards: command == .previous) {
                model.select(tab)
            }
        case .focusPromptBar:
            model.focusPromptBar()
        }
    }
}

/// `Open Beside` in the menu of a tab or a sidebar row: puts it at the right end of its project's split. No item
/// where that would do nothing (`ProjectSplit.offersBeside`).
struct OpenBesideItem: View {
    let id: String
    let project: String
    let model: AppModel

    var body: some View {
        if model.offersOpenBeside(id, in: project) {
            Button("Open Beside") { model.openBeside(id, in: project) }
        }
    }
}

/// What the menu of a tab offers besides its own window: to join the split, and for one of its tabs what can be done
/// with it and with the split as a whole.
private struct TabMenuItems: View {
    let model: AppModel
    let tab: ProjectTab
    let project: String

    var body: some View {
        if let surface = ProjectTabs.modSurfaceID(fromTab: tab.id),
           let web = model.modTabSurface(surfaceID: surface, in: project)?.web {
            Button("Restart Page") { model.restartWebPage(web) }
        }
        OpenBesideItem(id: tab.id, project: project, model: model)
        if tab.isGrouped {
            let window = TornOffItem.split(ProjectTabs.standardized(project))
            // In its own window the group shows every one of its panes, and the panel only says so.
            if !model.tornOff.contains(window) { Button("Show Alone") { model.showAlone(tab) } }
            Button("Take Out of Group") { model.removeFromSplit(tab.id, in: project) }
            Divider()
            Button("Ungroup") { model.dissolveSplit(project) }
            if model.tornOff.contains(window) {
                Button("Bring Group Back") { model.bringBack(window) }
            } else {
                Button("Open Group in Window") { model.tearOff(window, at: nil) }
            }
            Divider()
        }
    }
}

/// The Apps section shared by the strip's + menu and the sidebar's project + menu: one item per
/// app the project can open, each starting it; a manifest that doesn't validate shows its reason
/// disabled, rather than hiding the app. Nothing shows when the project has no apps.
@MainActor @ViewBuilder
func AppsMenuSection(model: AppModel, project: String) -> some View {
    let apps = model.apps(in: project)
    if !apps.isEmpty {
        Divider()
        Section("Apps") {
            ForEach(apps) { entry in
                switch entry.manifest {
                case .success:
                    Button(entry.name) { model.openApp(entry, in: project) }
                case .failure(let error):
                    Button("\(entry.name) — \(error.localizedDescription)") {}.disabled(true)
                }
            }
        }
    }
}

/// One tab. A session, terminal or Browser chip is also an AppKit drag source (`DragOutSource`) that
/// opens in a window when dragged out of the panel; the Board and apps just select.
private struct TabChip: View {
    /// What a chip does with its own window.
    struct WindowActions {
        let isTornOff: Bool
        /// Opens the window: centred on the point (screen coordinates), or beside the panel for nil.
        let tearOff: (CGPoint?) -> Void
        let bringBack: () -> Void

        /// The chip's menu item, and the same action for VoiceOver.
        var toggleTitle: LocalizedStringKey { isTornOff ? "Bring back" : "Open in Window" }

        func toggle() {
            if isTornOff { bringBack() } else { tearOff(nil) }
        }
    }

    let tab: ProjectTab
    let status: TUIStatus?
    /// A plain terminal's `$`: not for one an agent runs in, which reads as that agent.
    let showsShellMark: Bool
    let isSelected: Bool
    let underlines: Bool
    let menu: TabMenuItems?
    var windowActions: WindowActions?
    let onSelect: () -> Void
    let onClose: (() -> Void)?

    @State private var hovering = false

    var body: some View {
        interactive
            .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var interactive: some View {
        if let windowActions, let id = tab.dragID {
            // The source sits behind the chip: the label doesn't hit-test, so a press on it reaches the
            // source, and the × above stays a button.
            face(labelHitTests: false, windowActions: windowActions)
                .background {
                    DragOutSource(payload: Self.pasteboardItem(id), onClick: onSelect,
                                  onDraggedOut: { windowActions.tearOff($0) }, toolTip: tab.title)
                }
                .background(fill.allowsHitTesting(false))
                .contextMenu {
                    menu
                    Button(windowActions.toggleTitle, action: windowActions.toggle)
                }
                // The press is an AppKit view VoiceOver can't act on, so the chip says what it does.
                .accessibilityElement(children: .contain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(.default, onSelect)
                .accessibilityAction(named: windowActions.toggleTitle, windowActions.toggle)
        } else {
            let chip = face(labelHitTests: true, windowActions: nil)
                .background(fill)
                .contentShape(Rectangle())
                .onTapGesture(perform: onSelect)
                .help(tab.title)
            if tab.kind == .mod || tab.kind == .app {
                // A mod tab drops on a terminal's edge to split with it, as a terminal's chip does.
                chip.draggable(LinkCTerminalDrag(id: tab.id)).contextMenu { menu }
            } else {
                chip
            }
        }
    }

    private func face(labelHitTests: Bool, windowActions: WindowActions?) -> some View {
        TabChipFace(
            label: label, status: status, showsShellMark: showsShellMark,
            isTornOff: windowActions?.isTornOff == true, isSelected: isSelected, hovering: hovering,
            labelHitTests: labelHitTests, onClose: onClose,
            closeHelp: tab.closeHelp)
    }

    /// The Board reads as a word; a session or terminal by its title.
    private var label: String { tab.kind == .board ? "board" : tab.title }

    private var fill: some View {
        TabChipFill(isSelected: isSelected, hovering: hovering, underlines: underlines)
    }

    /// A tab's id on the pasteboard, under the type the panel's split edges, the strip and the
    /// sidebar accept, so the chip can also be dropped on a terminal's edge to split with it.
    private static func pasteboardItem(_ id: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        do {
            let data = try JSONEncoder().encode(LinkCTerminalDrag(id: id))
            item.setData(data, forType: NSPasteboard.PasteboardType(UTType.linkcTerminal.identifier))
        } catch {
            preconditionFailure("A terminal drag always encodes: \(error)")
        }
        return item
    }
}

/// ⌘1–⌘9, ⌃Tab and ⌘K, through a local key monitor installed only while the strip is showing. A
/// text field keeps them all, and a web page in an app tab keeps ⌘K.
@MainActor
final class TabKeys {
    var onCommand: (TabCommand) -> Void = { _ in }
    /// The window the strip itself lives in, from `WindowReader` — not just any key window, so
    /// a popover or the open panel being briefly key never steals these keys.
    var window: NSWindow?
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  let press = BoardInput.press(from: event),
                  let command = TabKeyMap.command(for: press, focus: KeyFocus.of(window.firstResponder)) else { return event }
            self.onCommand(command)
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The selected session's line on the tab row's right (`SessionLine`), and under it the subagents menu and the
/// session's tokens and spend. A shell in the project's own folder has none. Nothing for the Board, a split or an
/// app.
private struct TabRowHeader: View {
    let model: AppModel

    var body: some View {
        if model.boardProject == nil, model.splitProject == nil, model.appTab == nil, model.modTab == nil,
           model.browserProject == nil, let id = model.selectedId {
            if let session = model.sessions.first(where: { $0.id == id }) {
                let agents = model.visibleAgents(session.id)
                SessionLineView(
                    line: SessionLine.words(project: model.currentProject, folder: session.cwd,
                                            model: session.model.map(AgentCard.modelLabel) ?? session.agentKind.rawValue) ?? "",
                    usage: model.selectedUsageLabel
                ) {
                    if let note = model.limitNote(session) { Text(note).foregroundStyle(Theme.working) }
                    SessionLoadText(monitor: model.systemMonitor, id: id)
                    if !agents.isEmpty {
                        Menu {
                            ForEach(agents) { agent in
                                Button(agent.menuTitle(runningGlyph: Theme.glyph(.working))) { model.readingAgent = agent }
                            }
                        } label: {
                            Text(agents.count == 1 ? "1 subagent ▾" : "\(agents.count) subagents ▾")
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                }
            } else if let shell = model.shellRows.first(where: { $0.id == id }) {
                SessionLineView(line: SessionLine.words(project: model.currentProject, folder: shell.cwd, model: nil) ?? "") {
                    SessionLoadText(monitor: model.systemMonitor, id: id)
                }
            }
        }
    }
}

/// The cores and memory the session takes. Its body alone reads them, so new figures redraw these words only.
private struct SessionLoadText: View {
    let monitor: SystemMonitor
    let id: String

    var body: some View {
        if let load = monitor.loads[id] {
            Text(load.words).foregroundStyle(Theme.textTertiary).monospacedDigit().help(load.help)
        }
    }
}

/// `+ → Browser`: hidden while the project shows its Browser tab; disabled, saying why, when agent-browser
/// is not installed, as every agent reaches the browser through it.
private struct BrowserMenuItem: View {
    let model: AppModel

    var body: some View {
        if let project = model.currentProject, !model.browsers.isAdded(in: ProjectTabs.standardized(project)) {
            switch model.browsers.install {
            case .found?:
                Button("Browser") { model.addBrowser(in: project) }
            case .missing(let reason)?:
                Button("Browser — \(reason)") {}.disabled(true)
            case nil:
                Button("Browser — looking for agent-browser…") {}.disabled(true)
            }
        }
    }
}
