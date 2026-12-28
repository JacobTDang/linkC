import SwiftUI
import AppKit
import LinkCKit

// MARK: - Panel

/// The panel content: the left tree, the center (the selected terminal, an open screen, or the launcher)
/// and the inspector, folded by width, under the system bar and over the hint bar, on the solid
/// `Theme.surface` that `StatusPanelController`'s `SolidSurfaceView` also paints behind it.
struct PanelView: View {
    let model: AppModel

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var projectListKey = ProjectListKey()

    var body: some View {
        Group {
            if let error = model.setupError {
                SetupErrorView(message: error)
            } else {
                GeometryReader { geo in
                    let preferences = model.preferences
                    let columns = ShellLayout.columns(
                        width: geo.size.width, grid: TerminalStyle.grid(backingScale: displayScale),
                        // Only the tab row draws `»`, so the left column folds only while that row shows:
                        // on a screen or the launcher the tree stays, and the saved preference is unchanged.
                        leftCollapsed: preferences.leftColumnCollapsed && model.leftColumnCanFold,
                        overlayOpen: model.inspectorOverlayOpen,
                        side: preferences.inspectorSide, inspectorOn: preferences.showsInspector,
                        canvasOn: preferences.showsCanvas, canvasWidth: preferences.canvasWidth,
                        leftWidth: preferences.leftWidth)
                    VStack(spacing: 0) {
                        if preferences.showsSystemBar {
                            // In front of the columns: their drag handles and the tab strip reach up into the
                            // title bar's strip, which the bar now takes.
                            SystemBarHost(model: model).zIndex(1)
                        }
                        HStack(spacing: 0) {
                            if columns.stacked {
                                // One column at a time: a session, screen or tab replaces the tree, with «.
                                if model.selectedId != nil || model.activeScreen != nil || model.boardProject != nil
                                    || model.appTab != nil || model.modTab != nil || model.browserProject != nil {
                                    RightPane(model: model, showsBack: true, showsExpandLeft: false)
                                } else {
                                    Sidebar(model: model, isSplit: false)
                                }
                            } else {
                                if columns.showsLeft {
                                    // Only the column comes in: the center has its new width at once, so the
                                    // terminal is sized one time.
                                    Sidebar(model: model, isSplit: true, holdsInspector: columns.leftHoldsInspector)
                                        .frame(width: columns.leftWidth)
                                        .transition(.entrance(.back, reduceMotion: reduceMotion))
                                    ColumnDivider(edge: .trailing, width: columns.leftWidth, range: columns.leftRange,
                                                  usual: ShellLayout.defaultLeftWidth,
                                                  help: "Drag to resize the left column; double-click for its usual width") {
                                        preferences.leftWidth = $0
                                    }
                                }
                                RightPane(model: model, showsBack: false, showsExpandLeft: !columns.showsLeft)
                            }
                            if columns.right == .beside {
                                RightDivider(preferences: preferences, columns: columns)
                                RightColumn(model: model, columns: columns)
                            }
                        }
                        .overlay(alignment: .trailing) {
                            if columns.right == .overlay {
                                ZStack(alignment: .trailing) {
                                    // A click outside closes the overlay.
                                    Color.clear.contentShape(Rectangle())
                                        .onTapGesture { model.inspectorOverlayOpen = false }
                                    HStack(spacing: 0) {
                                        RightDivider(preferences: preferences, columns: columns)
                                        RightColumn(model: model, columns: columns)
                                            .background(Theme.surface)
                                    }
                                }
                            }
                        }
                        Hairline(axis: .horizontal)
                        HintBarHost(model: model, columns: columns)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .overlay(alignment: .topTrailing) {
                        CornerAlertsView(alerts: model.cornerAlerts, sessionTitle: { model.sessionTitles[$0] }) { model.open($0) }
                            .padding(.top, preferences.showsSystemBar ? SystemBarView.height + 1 : 0)
                    }
                    // Room beside the center again: the inspector shows there, so a stale overlay flag
                    // must not reopen it over the center later.
                    .onChange(of: columns.rightFits) { _, fits in
                        if fits { model.inspectorOverlayOpen = false }
                    }
                    .background(WindowReader { projectListKey.window = $0 })
                    .onChange(of: columns.stacked, initial: true) { _, stacked in projectListKey.stacked = stacked }
                    .onAppear { projectListKey.start(for: model) }
                    .onDisappear { projectListKey.stop() }
                }
                // The system bar takes the title bar's strip; inside it, the bar would sit under an empty one.
                .ignoresSafeArea(edges: model.preferences.showsSystemBar ? .top : [])
            }
        }
        .frame(minWidth: 300, maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
        .background(Theme.surface)
        .environment(\.colorScheme, Theme.colorScheme)
        // Stock controls (switches, pickers, spinners) inherit the system's blue accent
        // otherwise — the panel's controls take the UI periwinkle.
        .tint(Theme.ui)
        .environment(\.panelVisible, model.panelVisible)
    }
}

/// The right column's left edge, beside the center or over it: it resizes the mod canvas, and is a plain line on the
/// inspector.
private struct RightDivider: View {
    let preferences: AppPreferences
    let columns: ShellColumns

    var body: some View {
        if let range = columns.rightRange {
            ColumnDivider(edge: .leading, width: columns.rightWidth, range: range, usual: ShellLayout.defaultCanvasWidth,
                          help: "Drag to resize the mod canvas; double-click for its usual width") {
                preferences.canvasWidth = $0
            }
        } else {
            Hairline(axis: .vertical)
        }
    }
}

/// The right column, beside the center or over it: the mod canvas with the inspector on the left, else the
/// inspector.
private struct RightColumn: View {
    let model: AppModel
    let columns: ShellColumns

    var body: some View {
        switch columns.rightContent {
        case .canvas:
            ModCanvasView(model: model).frame(width: columns.rightWidth)
        case .inspector:
            InspectorHost(model: model, sessionId: model.panelInspectorSessionId, inWindow: false)
        }
    }
}

/// Whatever is open beside the sidebar: a screen (layered over any open terminal), the selected
/// session's terminal, or the launcher when nothing is open.
private struct RightPane: View {
    let model: AppModel
    let showsBack: Bool
    /// The left column is collapsed: the tab row offers `»` to bring it back.
    let showsExpandLeft: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Terminals bring their own (`TerminalContainer`): one view shows them all, and swaps what it holds.
        let entrance = AnyTransition.entrance(model.navigationHistory.lastMove, style: model.navigationHistory.lastStyle,
                                              reduceMotion: reduceMotion)
        ZStack {
            if let screen = model.activeScreen {
                VStack(spacing: 0) {
                    if showsBack {
                        HStack {
                            TUITextButton(label: "«", help: "Back") { model.goBack() }
                            Spacer()
                        }
                        .frame(height: 36)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                    }
                    ScreenHost(model: model, screen: screen)
                }
                .background(alignment: .top) {
                    WindowDragHandle().ignoresSafeArea(edges: .top).frame(height: 36)
                }
                .id(screen)
                .transition(entrance)
            } else if model.currentProject != nil {
                VStack(spacing: 0) {
                    ProjectTabStrip(model: model, onBack: showsBack ? { model.goBack() } : nil,
                                    onExpandLeft: showsExpandLeft ? { model.preferences.leftColumnCollapsed = false } : nil)
                    if let id = model.selectedId, let session = model.sessions.first(where: { $0.id == id }),
                       model.boardProject == nil, model.splitProject == nil, model.appTab == nil, model.modTab == nil, model.browserProject == nil,
                       let collisions = model.swarm(for: session.cwd)?.collisions, !collisions.isEmpty {
                        CollisionBanner(collisions: collisions)
                    }
                    Group {
                        if let split = model.splitProject {
                            if model.tornOff.contains(.split(split)) {
                                WindowedNote(model: model, item: .split(split))
                            } else {
                                SplitPane(model: model, project: split, host: nil)
                                    .id(split)
                            }
                        } else if let board = model.boardProject {
                            BoardPane(model: model, path: board)
                                .id(board)
                                .transition(entrance)
                        } else if let app = model.appTab {
                            Group {
                                if let host = model.host(of: app.id) {
                                    WindowedNote(model: model, item: host)
                                } else {
                                    AppTabPane(model: model, app: app)
                                }
                            }
                                .id(app.id)
                                .transition(entrance)
                        } else if let tab = model.modTab {
                            ModTabPane(model: model, tab: tab)
                                .id(tab.id)
                                .transition(entrance)
                        } else if let project = model.browserProject {
                            BrowserTabPane(model: model, project: project)
                                .id(project)
                                .transition(entrance)
                        } else {
                            TerminalPane(model: model)
                        }
                    }
                    .clipped()   // what comes in moves, but never onto the tab row or the left column
                    if model.promptBarOpen, let bar = model.promptBar {
                        PromptBarView(bar: bar, project: model.currentProject, focusRequest: model.promptBarFocusRequests,
                                      onFocusChange: { model.promptBarFocused = $0 },
                                      onClose: { model.closePromptBar() },
                                      onEscapeClose: { model.closePromptBar(returnFocus: true) })
                    }
                }
            } else {
                EmptyStateView(model: model)
                    .transition(entrance)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The open terminal. A subagent opened for reading swaps in for it until dismissed.
private struct TerminalPane: View {
    let model: AppModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let reading = model.readingAgent {
                AgentReaderView(agent: currentAgent(reading)) { model.readingAgent = nil }
                    .transition(.entrance(reduceMotion: reduceMotion))
            } else {
                terminal
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .overlay(alignment: .leading) {
            if model.readingAgent == nil, let id = model.selectedId, model.host(of: id) == nil, let session = model.selectedTerminal {
                PromptRailHost(model: model, session: session, id: id)
            }
        }
        .onChange(of: model.selectedId, initial: true) { _, _ in
            // A selection that did not come through `focus` or `select` (a notification, a session ending)
            // also ends the reading.
            model.readingAgent = nil
        }
        // By the terminal, not the session: a restarted session has a new terminal under the same id.
        .onChange(of: model.selectedTerminal.map(ObjectIdentifier.init), initial: true) { _, _ in
            TerminalStyle.apply(to: model.selectedTerminal)
        }
    }

    /// The terminal's live view lives in one host. When a window holds it (its own, or its split's),
    /// the panel shows a note, hands `TerminalContainer` no session so it never takes the view, and
    /// drops nothing onto it.
    @ViewBuilder private var terminal: some View {
        let host = model.selectedId.flatMap { model.host(of: $0) }
        let session = host == nil ? model.selectedTerminal : nil
        ZStack {
            TerminalContainer(session: session, entrance: Motion.entrance(model.navigationHistory.lastMove, style: model.navigationHistory.lastStyle,
                                                                                   reduceMotion: reduceMotion))
            if let host {
                WindowedNote(model: model, item: host)
            } else if session == nil {
                Text("Select a session")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .terminalDropTarget(model: model, target: session == nil ? nil : model.selectedId,
                            project: model.currentProject)
    }

    /// Re-resolve the opened agent so a completion arriving mid-read fills the body in.
    /// Resolved against the full run list, not `visibleAgents` — a swept run leaves the
    /// visible set, and the reader must not freeze on its "still working" snapshot.
    private func currentAgent(_ agent: AgentRun) -> AgentRun {
        guard let id = model.selectedId else { return agent }
        return model.usage.sessionAgents(id).first { $0.id == agent.id } ?? agent
    }
}

// MARK: - Screens

/// Hosts a screen opened from the sidebar, filling the right pane. The selection underneath
/// stays put, so closing the screen lands the user exactly where they were.
private struct ScreenHost: View {
    let model: AppModel
    let screen: PanelScreen

    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .newSession: EmptyStateView(model: model)
        case .mcpServers: MCPServersScreen(model: model)
        case .skills: SkillsScreen(model: model)
        case .terminals: TerminalsScreen(model: model)
        case .toolServers: ToolServersScreen(model: model)
        case .settings: SettingsScreen(model: model)
        case .activity: ActivityScreen(model: model)
        }
    }
}

// MARK: - Chrome buttons

/// A bare chrome glyph button — no box, no border. Hover raises it with a soft circular wash.
struct ChromeButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ChromeGlyph(systemName: systemName, hovering: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// The chrome glyph drawn inside `ChromeButton`, which owns the hover state.
struct ChromeGlyph: View {
    let systemName: String
    let hovering: Bool

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(hovering ? Theme.textPrimary : Theme.textSecondary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(hovering ? Theme.hover : Color.clear))
            .contentShape(Circle())
            .animation(Theme.hoverEase, value: hovering)
    }
}

// MARK: - Screen content helpers

/// A quiet uppercase section label for the screens.
struct SectionHeader: View {
    let title: String

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.textTertiary)
            Spacer()
        }
        .padding(.horizontal, 4)
    }
}

/// The card's monospaced output preview, sitting directly on the card fill.
/// Falls back to a dim placeholder when there's nothing to show yet, so a fresh card never reads as blank or broken.
struct PreviewText: View {
    let text: String
    var leadingPadding: CGFloat = 2

    var body: some View {
        Group {
            if text.isEmpty {
                Text("starting…").foregroundStyle(Theme.textTertiary)
            } else {
                Text(text).foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .lineLimit(3)
        .truncationMode(.tail)
        .multilineTextAlignment(.leading)
        // A fixed 3-line well: the height is reserved (blank lines allowed) so a card never
        // resizes as its output changes.
        .frame(
            maxWidth: .infinity,
            minHeight: Theme.previewHeight, maxHeight: Theme.previewHeight,
            alignment: .topLeading
        )
        .padding(.leading, leadingPadding)
    }
}

// MARK: - Empty state

/// The right pane's fallback: nothing selected, no screen open. A halo hero with the primary
/// New session action, quiet Continue/Resume beneath, recent folders as one-tap starters, and
/// a faint quit link in the corner.
private struct EmptyStateView: View {
    let model: AppModel

    var body: some View {
        // Centered while it fits; a short panel scrolls rather than clipping the chips. The
        // drag handle sits on the scrolled content itself, not the ScrollView's background: a
        // click in the top band would otherwise land on the scroll view's clip view and never
        // reach it.
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                hero
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                    .background(alignment: .top) {
                        WindowDragHandle().ignoresSafeArea(edges: .top).frame(height: 36)
                    }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            QuietLink("quit linkC", size: 10) { NSApplication.shared.terminate(nil) }
                .padding(12)
        }
    }

    private var hero: some View {
        VStack(spacing: 0) {
            HeroGlyph()
            Text("Ready when you are")
                .font(Theme.mono(17, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
                .padding(.top, 12)
            Text("Autonomous agent & terminal sessions run right here.")
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textTertiary)
                .padding(.top, 3)
            if let agent = model.defaultAgent {
                Button("New session") { model.newSession(agent: agent, mode: .new) }
                    .buttonStyle(PrimaryButtonStyle())
                    .padding(.top, 18)
                HStack(spacing: 6) {
                    QuietLink("Continue last") { model.newSession(agent: agent, mode: .continueLast) }
                    Text("·")
                        .font(Theme.mono(Theme.smallSize))
                        .foregroundStyle(Theme.textTertiary)
                    QuietLink("Resume…") { model.newSession(agent: agent, mode: .resume) }
                }
                .padding(.top, 10)
            } else {
                QuietLink("Every provider is off. Turn one on in Settings > Providers.") {
                    model.openSettings(.providers)
                }
                .padding(.top, 18)
            }
            if let agent = model.defaultAgent, !model.recentFolders.isEmpty {
                jumpBackIn(agent).padding(.top, 26)
            }
        }
    }

    /// The void gains function: the last few launch folders as one-tap session starters —
    /// no folder picker in the way.
    private func jumpBackIn(_ agent: AgentKind) -> some View {
        VStack(spacing: 8) {
            Text("JUMP BACK IN")
                .font(Theme.mono(9, weight: .bold))
                .tracking(0.9)
                .foregroundStyle(Theme.textTertiary)
            HStack(spacing: 8) {
                ForEach(model.recentFolders, id: \.self) { path in
                    FolderChip(
                        path: path,
                        action: { model.startSession(in: path, agent: agent) },
                        agents: model.preferences.agentModels.enabledPeers,
                        onStartWith: { agent in model.startSession(in: path, agent: agent) }
                    )
                }
            }
        }
    }
}

/// The empty state's glyph: what this panel does, said once. A still symbol rather than a
/// breathing halo — an empty screen is an invitation to act, not an ambient animation.
private struct HeroGlyph: View {
    var body: some View {
        Image(systemName: "apple.terminal")
            .font(.system(size: 40, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(Theme.accent.opacity(0.85))
            .frame(width: 74, height: 64)
    }
}

/// One recent folder as a quiet capsule chip: the folder's name with its tilde-abbreviated
/// parent, warming on hover. Tapping starts a new session there directly.
private struct FolderChip: View {
    let path: String
    let action: () -> Void
    /// The agents the context menu offers.
    var agents: [AgentKind] = []
    var onStartWith: ((AgentKind) -> Void)? = nil

    @State private var hovering = false

    var body: some View {
        let name = (path as NSString).lastPathComponent
        let parent = ((path as NSString).deletingLastPathComponent as NSString)
            .abbreviatingWithTildeInPath
        Button(action: action) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(hovering ? Theme.textPrimary : Theme.textSecondary)
                Text(parent)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            }
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(hovering ? Theme.hover : Color.white.opacity(0.055))
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(Theme.hoverEase, value: hovering)
        .onHover { hovering = $0 }
        .help("Start a new session in \(name)")
        .contextMenu {
            ForEach(agents, id: \.self) { kind in
                Button("Start with \(kind.displayName)") {
                    onStartWith?(kind)
                }
            }
        }
    }
}

/// A small muted text action — tertiary grey that warms to secondary on hover.
struct QuietLink: View {
    let title: String
    let size: CGFloat
    let action: () -> Void

    @State private var hovering = false

    init(_ title: String, size: CGFloat = 11, action: @escaping () -> Void) {
        self.title = title
        self.size = size
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: size))
                .foregroundStyle(hovering ? Theme.textSecondary : Theme.textTertiary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(Theme.hoverEase, value: hovering)
        .onHover { hovering = $0 }
    }
}

// MARK: - Setup error

private struct SetupErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundStyle(Theme.statusError)
            Text("Setup needed")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button("Quit linkC") { NSApplication.shared.terminate(nil) }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Error bar

/// A one-off failure on a screen, as one line of red monospace: `× message`. The panel itself shows its
/// errors in the hint bar.
struct ErrorBar: View {
    let message: String

    var body: some View {
        Text("× " + message)
            .font(Theme.mono(Theme.smallSize))
            .foregroundStyle(Theme.error)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
    }
}

// MARK: - Button style

/// The one prominent action: a flat accent capsule, like any prominent button on the
/// system. The colour is the emphasis — a gradient, an inner highlight and a glow on top
/// of it are three more ways to say the same thing.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 9)
            .background(Capsule().fill(Theme.accent))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}
