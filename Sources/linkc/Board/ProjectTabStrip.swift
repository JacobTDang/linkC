import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LinkCKit

/// The strip above the right pane, tabs as words: the project's Board, then its Split when it has one
/// showing, then a tab per session, then +, and the selected session's line on the right. ⌘1–⌘9 pick a
/// tab, ⌃Tab cycles and ⌘K opens the prompt block below, through a local key monitor that exists only
/// while the strip does.
struct ProjectTabStrip: View {
    let model: AppModel
    let onBack: (() -> Void)?
    /// Shows the left column again; nil while it is showing. Draws `»` at the far left.
    let onExpandLeft: (() -> Void)?

    @State private var confirming: ProjectTab?
    @State private var keys = TabKeys()

    var body: some View {
        // A terminal-read action isn't observable, so the strip re-reads once a second while
        // one of its sessions is working, and hourly (effectively never) otherwise — one
        // `TimelineView`, same schedule type either way, so switching the interval never tears
        // down the key monitor or the confirmation dialog below, which stay on this outer view.
        let anyWorking = model.projectHasWorkingSession
        TimelineView(.periodic(from: .now, by: anyWorking ? 1 : 3600)) { _ in
            let tabs = model.projectTabs
            let selected = model.selectedTabID
            HStack(alignment: .center, spacing: 0) {
                if let onBack {
                    TUITextButton(label: "«", help: "Back", action: onBack)
                } else if let onExpandLeft {
                    TUITextButton(label: "»", help: "Show the project list", action: onExpandLeft)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(tabs) { tab in
                            TabChip(tab: tab, status: model.tabStatus(tab.id), isSelected: tab.id == selected,
                                    windowActions: windowActions(for: tab),
                                    onSelect: { model.select(tab) },
                                    onClose: tab.kind == .board ? nil : { requestClose(tab) })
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
                            if let project = model.currentProject {
                                AppsMenuSection(model: model, project: project)
                            }
                        } label: {
                            Text(" + ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Add an agent to this project")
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
        }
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
        .confirmationDialog(
            "Stop \(confirming?.title ?? "this session")?",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            presenting: confirming
        ) { tab in
            Button("Stop", role: .destructive) { model.close(tab) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It's in the middle of a turn.")
        }
    }

    /// A session mid-turn asks first; an idle one closes at once.
    private func requestClose(_ tab: ProjectTab) {
        if tab.isWorking {
            confirming = tab
        } else {
            model.close(tab)
        }
    }

    /// What a chip can open in its own window: a session or terminal, or the project's Split. nil for
    /// the Board and apps, which have no window of their own. The closures run later, from AppKit.
    private func windowActions(for tab: ProjectTab) -> TabChip.WindowActions? {
        let item: TornOffItem
        switch tab.kind {
        case .agent, .terminal:
            item = .terminal(tab.id)
        case .split:
            guard let project = model.currentProject else { return nil }
            item = .split(ProjectTabs.standardized(project))
        case .board, .app:
            return nil
        }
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

/// One tab. A session, terminal or Split chip is also an AppKit drag source (`DragOutSource`) that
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
    let isSelected: Bool
    var windowActions: WindowActions?
    let onSelect: () -> Void
    let onClose: (() -> Void)?

    @State private var hovering = false

    /// The type of a Split chip's drag. Nothing accepts it, so only dragging out does anything.
    private static let splitTabType = NSPasteboard.PasteboardType("com.linkc.split-tab")

    var body: some View {
        interactive
            .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var interactive: some View {
        if let windowActions {
            // The source sits behind the chip: the label doesn't hit-test, so a press on it reaches the
            // source, and the × above stays a button.
            content(labelHitTests: false, windowActions: windowActions)
                .background {
                    DragOutSource(payload: dragPayload, onClick: onSelect,
                                  onDraggedOut: { windowActions.tearOff($0) }, toolTip: tab.title)
                }
                .background(fill.allowsHitTesting(false))
                .contextMenu {
                    Button(windowActions.toggleTitle, action: windowActions.toggle)
                }
                // The press is an AppKit view VoiceOver can't act on, so the chip says what it does.
                .accessibilityElement(children: .contain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(.default, onSelect)
                .accessibilityAction(named: windowActions.toggleTitle, windowActions.toggle)
        } else {
            content(labelHitTests: true, windowActions: nil)
                .background(fill)
                .contentShape(Rectangle())
                .onTapGesture(perform: onSelect)
                .help(tab.title)
        }
    }

    private func content(labelHitTests: Bool, windowActions: WindowActions?) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                if let status {
                    Text(status.glyph + " ").foregroundStyle(Theme.tone(status.tone))
                } else if tab.kind == .terminal {
                    Text("$ ").foregroundStyle(Theme.textTertiary)
                }
                Text(label).lineLimit(1).truncationMode(.tail)
                if windowActions?.isTornOff == true {
                    Text(" ⧉").foregroundStyle(Theme.textTertiary)
                }
            }
            .allowsHitTesting(labelHitTests)
            if let onClose {
                Button(action: onClose) { Text(" ×").foregroundStyle(Theme.textTertiary) }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    .help(tab.kind == .split ? "Close the split" : "Stop this session")
            }
        }
        .font(Theme.mono())
        .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
        .padding(.horizontal, 10)
        .frame(maxWidth: 200)
        .frame(height: 26)
        .fixedSize(horizontal: true, vertical: false)
    }

    /// The Board and Split read as words; a session or terminal by its title.
    private var label: String {
        switch tab.kind {
        case .board: return "board"
        case .split: return "split"
        default: return tab.title
        }
    }

    private var fill: some View {
        (isSelected ? Theme.raised : (hovering ? Theme.raisedHover : Color.clear))
            .overlay(alignment: .bottom) {
                if isSelected { Rectangle().fill(Theme.ui).frame(height: 2) }
            }
    }

    /// A session or terminal chip carries what the panel's split edges, the strip and the sidebar
    /// accept, so it can also be dropped on a terminal's edge to split with it.
    private var dragPayload: NSPasteboardItem {
        let item = NSPasteboardItem()
        switch tab.kind {
        case .agent, .terminal:
            do {
                let data = try JSONEncoder().encode(LinkCTerminalDrag(id: tab.id))
                item.setData(data, forType: NSPasteboard.PasteboardType(UTType.linkcTerminal.identifier))
            } catch {
                preconditionFailure("A terminal drag always encodes: \(error)")
            }
        case .split:
            item.setString(tab.id, forType: Self.splitTabType)
        case .board, .app:
            preconditionFailure("Only a session, terminal or Split chip drags.")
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

/// The selected session's line on the tab row's right: `project · model`, and under it the subagents
/// menu and the session's tokens and spend. A shell shows `project · folder`. Nothing for the Board,
/// a split or an app.
private struct TabRowHeader: View {
    let model: AppModel

    /// One subagent in the menu: a `●` while it runs, its type and description, and its age.
    private static func menuTitle(_ agent: AgentRun) -> String {
        let name = [agent.type, agent.description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let age = AgeFormat.compact(from: agent.startedAt, to: agent.endedAt ?? Date())
        return (agent.isRunning ? TUIStatus.working.glyph + " " : "") + name + " · " + age
    }

    var body: some View {
        if model.boardProject == nil, model.splitProject == nil, model.appTab == nil, let id = model.selectedId {
            if let session = model.sessions.first(where: { $0.id == id }) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text([URL(fileURLWithPath: session.cwd).lastPathComponent,
                          session.model.map(AgentCard.modelLabel) ?? session.agentKind.rawValue].joined(separator: " · "))
                        .foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 10) {
                        let agents = model.visibleAgents(session.id)
                        if !agents.isEmpty {
                            Menu {
                                ForEach(agents) { agent in
                                    Button(Self.menuTitle(agent)) { model.readingAgent = agent }
                                }
                            } label: {
                                Text(agents.count == 1 ? "1 subagent ▾" : "\(agents.count) subagents ▾")
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        }
                        if let usage = model.selectedUsageLabel {
                            Text(usage).foregroundStyle(Theme.textTertiary).monospacedDigit()
                        }
                    }
                }
                .font(Theme.mono(Theme.smallSize))
                .lineLimit(1)
            } else if let shell = model.shellRows.first(where: { $0.id == id }) {
                Text([model.currentProject.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "",
                      URL(fileURLWithPath: shell.cwd).lastPathComponent].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
    }
}
