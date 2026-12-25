import SwiftUI
import AppKit
import CoreTransferable
import UniformTypeIdentifiers
import LinkCKit

extension UTType {
    static let linkcTerminal = UTType(exportedAs: "com.linkc.terminal", conformingTo: .data)
}

/// A transferable drag payload representing a live linkC terminal: filed under a project in the
/// sidebar, or dropped on another terminal's edge to split with it. Using a dedicated UTType
/// prevents project rows and the Terminals section header from highlighting when hovering
/// arbitrary text drags.
struct LinkCTerminalDrag: Transferable, Codable, Equatable, Sendable {
    let id: String
    /// Whether the drag began on a split pane's title row rather than a tab or a sidebar row. Only
    /// a pane dropped on the tab strip leaves the split.
    let fromPane: Bool

    init(id: String, fromPane: Bool = false) {
        self.id = id
        self.fromPane = fromPane
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .linkcTerminal)
    }
}

/// A small hover action glyph inside a row.
struct RowGlyph: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
    }
}

/// The 6pt state dot beside a pane's title in a split: coral when something wants you, soft white
/// while it works, an empty slot when idle.
struct StateDotView: View {
    let dot: ProjectDot

    var body: some View {
        switch dot {
        case .none:
            Color.clear.frame(width: 6, height: 6)
        case .working:
            Circle()
                .fill(Theme.statusWorking)
                .frame(width: 6, height: 6)
        case .attention:
            Circle()
                .fill(Theme.accent)
                .frame(width: 6, height: 6)
        }
    }
}

private struct AgeTimelineSchedule: TimelineSchedule {
    let since: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(current: startDate, since: since)
    }

    struct Entries: Sequence, IteratorProtocol {
        var current: Date
        let since: Date

        mutating func next() -> Date? {
            let nextDate = AgeScheduleRule.nextTick(after: current, since: since)
            current = nextDate
            return nextDate
        }
    }
}

/// The live terminal a sidebar drop carries, or nil — logged — when the payload is anything else.
@MainActor private func droppedTerminalID(_ items: [LinkCTerminalDrag], model: AppModel) -> String? {
    guard let item = items.first else {
        NSLog("[linkC] drag ignored: empty payload")
        return nil
    }
    let id = item.id
    guard model.shellRows.contains(where: { $0.id == id }) else {
        NSLog("[linkC] drag ignored: no live terminal with id %@", id)
        return nil
    }
    return id
}

/// Shared actions and help text for a restorable shell, used across the Terminals screen and sidebar.
@MainActor
struct RestorableShellActions {
    let shell: RestorableShell
    let restore: () -> Void
    let forget: () -> Void

    init(shell: RestorableShell, model: AppModel) {
        self.shell = shell
        self.restore = { model.restoreShell(shell) }
        self.forget = { model.forgetShell(shell) }
    }

    init(shell: RestorableShell, onRestore: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.shell = shell
        self.restore = onRestore
        self.forget = onDismiss
    }

    var restoreHelp: String {
        shell.command.map { "Re-run: \($0)" } ?? "Open a fresh shell in this folder"
    }

    var forgetHelp: String {
        "Forget this terminal"
    }
}

/// The left column: the project tree with one line per session and unfiled terminals, then with the inspector
/// on the left its sections (`LeftColumnStack`), the attention block while anything needs you, and the footer.
/// `isSplit`: it sits beside the center, so it can collapse (where `leftColumnCanFold` says it can); in a narrow
/// panel it fills the panel instead.
struct Sidebar: View {
    let model: AppModel
    var isSplit: Bool
    /// The inspector's sections stack under the tree.
    var holdsInspector = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The block's retry words read what is not observable (inbox files, the rate-limit clock); the
        // signal re-renders this when that changes.
        let _ = model.sidebarSignal.signal
        let attention = AttentionBlock(items: model.attentionItems())
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("\(model.liveSessionCount) live")
                    .font(Theme.mono(Theme.smallSize)).monospacedDigit().foregroundStyle(Theme.textTertiary)
                    .allowsHitTesting(false)
                Spacer()
                if isSplit, model.leftColumnCanFold {
                    TUITextButton(label: "«", help: ProjectListShortcut.hideHelp) {
                        model.preferences.leftColumnCollapsed = true
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, -3) // the button's own padding: its « ends on the column's right edge
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .background(WindowDragHandle().ignoresSafeArea(edges: .top))
            LeftColumnStack(model: model, holdsInspector: holdsInspector)
            AttentionBlockView(block: attention) { model.openAttentionItem($0) }
                .zIndex(1)
            Hairline(axis: .horizontal)
            LeftFooter(
                hasUpdate: model.updateAvailable != nil,
                updateHelp: model.updateAvailable.map { "Install & restart · build \($0.fromBuild) → \($0.toBuild)" } ?? "",
                onUpdate: { model.installUpdate() }
            ) {
                NewMenu(model: model)
            } screensMenu: {
                ScreensMenu(model: model)
            }
        }
        // The column's layout eases only when the block appears or goes: the tree makes room above it. Every other
        // change, a row added to the block, a count, the tree, does not animate. With Reduce Motion the
        // tree does not move by ease; the block alone fades.
        .animation(reduceMotion ? nil : .easeOut(duration: AttentionBlock.slideDuration), value: attention.isShown)
    }
}

/// `+ new`: the sessions and terminals that ended, while there are any; then the new-session screen, a
/// one-click launch for every agent and a plain terminal.
private struct NewMenu: View {
    let model: AppModel

    private static let startable: [AgentKind] = [.claude, .agy, .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .dsh, .codex]
    private static let continuable: [AgentKind] = [.claude, .agy, .cursor, .grok, .freebuff, .kilo, .opencode, .codex]
    private static let resumable: [AgentKind] = [.claude, .agy, .cursor, .grok, .codex]

    private static func name(_ kind: AgentKind) -> String {
        switch kind {
        case .agy: return "Antigravity (agy)"
        case .cursor: return "Cursor Agent"
        default: return kind.shortName
        }
    }

    /// `agents` without the ones turned off in Settings > Providers.
    private func enabled(_ agents: [AgentKind]) -> [AgentKind] {
        agents.filter(model.preferences.agentModels.isEnabled)
    }

    var body: some View {
        Menu {
            if !model.restorables.isEmpty || !model.restorableShells.isEmpty {
                restoreEarlier
                Divider()
            }
            Button("New session…") { model.open(.newSession) }
            Divider()
            Section("Autonomous Agent") {
                ForEach(enabled(Self.startable), id: \.self) { kind in
                    Button("New \(Self.name(kind)) session…") { model.newSession(agent: kind, mode: .new) }
                }
            }
            Section("Terminal") {
                Button("New terminal (zsh)…") { model.newShellTerminal() }
            }
            Divider()
            Menu("Continue last…") {
                ForEach(enabled(Self.continuable), id: \.self) { kind in
                    Button(Self.name(kind)) { model.newSession(agent: kind, mode: .continueLast) }
                }
            }
            Menu("Resume…") {
                ForEach(enabled(Self.resumable), id: \.self) { kind in
                    Button(Self.name(kind)) { model.newSession(agent: kind, mode: .resume) }
                }
            }
        } label: {
            Text("+ new").font(Theme.mono()).foregroundStyle(Theme.ui)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New session")
    }

    /// What ended after an update or a quit, to start again: each agent session, with the other agents it
    /// can restart as, and each terminal.
    private var restoreEarlier: some View {
        Menu("Restore earlier (\(model.restorables.count + model.restorableShells.count))") {
            ForEach(model.restorables) { session in
                Menu(Self.title(of: session)) {
                    Button("Restore") { model.restore(session) }
                        .help("Restore \(session.agentKind.displayName) in \((session.cwd as NSString).abbreviatingWithTildeInPath)")
                    let peers = model.preferences.agentModels.enabledPeers
                    if !peers.isEmpty {
                        Divider()
                        ForEach(peers, id: \.self) { kind in
                            Button("Restore as \(kind.displayName)") { model.restore(session, as: kind) }
                        }
                    }
                    Divider()
                    Button("Forget") { model.dismiss(session) }
                }
            }
            ForEach(model.restorableShells) { shell in
                let actions = RestorableShellActions(shell: shell, model: model)
                Menu("$ \(shell.title)") {
                    Button("Restore", action: actions.restore).help(actions.restoreHelp)
                    Button("Forget", action: actions.forget).help(actions.forgetHelp)
                }
            }
            if model.restorables.count > 1 {
                Divider()
                Button("Restore all") { model.restoreAll() }
                    .help("Restore every previous session")
            }
        }
    }

    /// `title · project`, and when it ended if that is known.
    private static func title(of session: RestorableSession) -> String {
        let project = URL(fileURLWithPath: session.cwd).lastPathComponent
        let ended = session.endedLabel(now: Date()).map { " · " + $0 } ?? ""
        return "\(session.title) · \(project)\(ended)"
    }
}

/// `≡ menu`: every screen, then Quit.
private struct ScreensMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button("Activity") { model.open(.activity) }
            Button("Skills") { model.open(.skills) }
            Button("MCP servers") { model.open(.mcpServers) }
            Button("Tool servers") { model.open(.toolServers) }
            Button("Mods") { model.openSettings(.mods) }
            Button("Terminals") { model.open(.terminals) }
            Button("Settings") { model.open(.settings) }
            Divider()
            Button("Quit linkC") { NSApplication.shared.terminate(nil) }
        } label: {
            Text("≡ menu").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Screens and Quit")
    }
}

/// A project, then, while it is open, its sessions and terminals and those of its worktrees.
struct ProjectGroupView: View {
    let project: SidebarProject
    let model: AppModel
    /// Opens the blackboard of a folder: the project's, or one of its worktrees'.
    let onInspect: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ProjectHeaderRow(
                name: project.name,
                isExpanded: project.isExpanded,
                wantsYou: project.wantsYou,
                rowCount: project.rowCount,
                acceptsPermissions: model.sidebarState.acceptsPermissions(in: project.path),
                help: (project.path as NSString).abbreviatingWithTildeInPath,
                onToggle: {
                    withAnimation(Theme.fold(reduceMotion: reduceMotion)) {
                        model.sidebarState.setExpanded(project.path, !project.isExpanded)
                    }
                }
            ) {
                FolderActions(folder: project.path, name: project.name, model: model) { menu }
            }
            .contextMenu { menu }
            .modifier(TerminalDrop(folder: project.path, model: model))
            // The space that sets one project apart from the next.
            .padding(.top, 8)
            if project.isExpanded {
                ForEach(project.sessions) { SessionTreeRow(row: $0, model: model) }
                ForEach(project.terminals) { TerminalTreeRow(row: $0, model: model) }
                modBlocks(project.path)
                ForEach(project.worktrees) { worktree in
                    WorktreeGroupView(worktree: worktree, projectAccepts: model.sidebarState.acceptsPermissions(in: project.path),
                                      model: model, onInspect: onInspect)
                    modBlocks(worktree.path)
                }
            }
        }
        // Rows that fold go under the project's edge, not through the name of the next one moving up.
        .clipped()
    }

    /// What mods draw sits under the rows of the folder on screen.
    @ViewBuilder private func modBlocks(_ folder: String) -> some View {
        if model.currentProject.map(ProjectPath.canonical) == ProjectPath.canonical(folder) {
            ModSidebarBlocks(model: model, project: folder)
        }
    }

    /// The project's menu, under `…` and on a right-click.
    @ViewBuilder private var menu: some View {
        Button("Blackboard & handoff") { onInspect(project.path) }
        Toggle("Auto-accept permission prompts", isOn: Binding(
            get: { model.sidebarState.acceptsPermissions(in: project.path) },
            set: { model.sidebarState.setAcceptsPermissions(in: project.path, $0) }))
        Divider()
        // A terminal the user started an agent in is theirs: closing it takes its shell too, so it is
        // closed from its own row or tab.
        Button(project.worktrees.isEmpty ? "Stop all sessions" : "Stop all sessions, worktrees too") {
            project.launchedSessions.forEach(model.stop)
        }
        .disabled(project.launchedSessions.isEmpty)
    }
}

/// A worktree inside its project: its line, then its sessions and terminals one step in.
private struct WorktreeGroupView: View {
    let worktree: SidebarWorktree
    /// Its project's auto-accept is on, and covers it.
    let projectAccepts: Bool
    let model: AppModel
    let onInspect: (String) -> Void

    private var acceptsByItself: Bool { model.sidebarState.acceptsPermissions(in: worktree.path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WorktreeHeaderRow(
                name: worktree.name,
                acceptsPermissions: acceptsByItself && !projectAccepts,
                help: (worktree.path as NSString).abbreviatingWithTildeInPath
            ) {
                FolderActions(folder: worktree.path, name: worktree.name, model: model) { menu }
            }
            .contextMenu { menu }
            .modifier(TerminalDrop(folder: worktree.path, model: model))
            .padding(.top, 4)
            ForEach(worktree.sessions) { SessionTreeRow(row: $0, isNested: true, model: model) }
            ForEach(worktree.terminals) { TerminalTreeRow(row: $0, isNested: true, model: model) }
        }
    }

    @ViewBuilder private var menu: some View {
        Button("Blackboard & handoff") { onInspect(worktree.path) }
        // Its project's switch covers it. One set here before that did still holds, so it can be taken off.
        if acceptsByItself {
            Button("Stop auto-accepting for this worktree alone") {
                model.sidebarState.setAcceptsPermissions(in: worktree.path, false)
            }
        }
        Divider()
        Button("Stop this worktree's sessions") { worktree.launchedSessions.forEach(model.stop) }
            .disabled(worktree.launchedSessions.isEmpty)
    }
}

/// `+` and `…` on the line of a project or a worktree: what to start in its folder, and its menu.
private struct FolderActions<Items: View>: View {
    let folder: String
    let name: String
    let model: AppModel
    @ViewBuilder let menu: () -> Items

    var body: some View {
        Menu {
            ForEach(model.preferences.agentModels.enabledPeers, id: \.self) { kind in
                Button("Add \(kind.displayName)") { model.spawnTeammate(in: folder, agent: kind) }
            }
            Divider()
            Button("New terminal") { model.newTerminal(in: folder) }
            AppsMenuSection(model: model, project: folder)
        } label: {
            Text("+ ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Add an agent to \(name)")
        Menu(content: menu) {
            Text("… ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("More for \(name)")
    }
}

/// Files a terminal dropped on the line of a project or a worktree under its folder.
private struct TerminalDrop: ViewModifier {
    let folder: String
    let model: AppModel

    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isTargeted { Rectangle().stroke(Theme.ui, lineWidth: 1) }
            }
            .dropDestination(for: LinkCTerminalDrag.self) { items, _ in
                guard let id = droppedTerminalID(items, model: model) else { return false }
                model.sidebarState.file(terminal: id, under: folder)
                return true
            } isTargeted: { isTargeted = $0 }
    }
}

/// A live session in the tree: one line, its glyph spinning while it works. At rest its right edge holds what mods
/// label it and one word of its own (`SidebarRowText.note`); the pointer swaps that word for its age or its subagents.
private struct SessionTreeRow: View {
    let row: SidebarSessionRow
    var isNested = false
    let model: AppModel

    /// The row's state, and since when: its age only shows under the pointer.
    private var spoken: Text {
        let words = SidebarRowText.spoken(row)
        guard case .age(_, let since) = row.status.format else { return Text(words) }
        return Text("\(words), since \(since, style: .time)")
    }

    var body: some View {
        TreeRow(status: TUIGlyph.session(state: row.state, tone: row.status.tone, limited: row.status.isRateLimited),
                title: row.title,
                isSelected: model.treeRowIsSelected(row.id),
                help: SidebarRowText.help(row),
                spoken: spoken,
                isNested: isNested,
                action: { model.focus(row.id) }) { hovering in
            HStack(spacing: 4) {
                SessionLabelTags(labels: model.modHost?.labels(forSession: row.id) ?? [])
                if hovering {
                    SessionStatusLabel(status: row.status)
                    TUITextButton(label: "×", help: row.adopted ? "Close this terminal" : "Stop this session") {
                        model.stop(row.id)
                    }
                    .padding(.trailing, -3)
                } else {
                    switch SidebarRowText.note(row) {
                    case .none: EmptyView()
                    case .role(let role): RowNote(text: role.tag, color: Theme.textTertiary)
                    case .stopped(let why): RowNote(text: why, color: SessionStatusLabel.color(row.status))
                    }
                }
            }
        }
        .draggable(LinkCTerminalDrag(id: row.id))
        .contextMenu {
            if let project = model.project(ofTerminal: row.id) {
                OpenBesideItem(id: row.id, project: project, model: model)
            }
            Menu("Label as") {
                ForEach(SessionRole.allCases, id: \.self) { role in
                    Toggle(role.rawValue.capitalized, isOn: Binding(
                        get: { row.role == role },
                        set: { model.sidebarState.setLabel($0 ? role : nil, of: row.id) }))
                }
            }
            if let label = row.label {
                Button("Remove \(label.rawValue) label") { model.sidebarState.setLabel(nil, of: row.id) }
            }
            // A terminal the user filed under another project goes back to its folder's.
            if let filed = row.filedUnder {
                Button("Move out of \(URL(fileURLWithPath: filed).lastPathComponent)") {
                    model.sidebarState.unfile(terminal: row.id)
                }
            }
            SessionRestartItem(id: row.id, agent: row.agentKind, model: model)
            Menu("Hand off to") {
                ForEach(model.preferences.agentModels.enabledPeers, id: \.self) { kind in
                    Menu(kind.displayName) {
                        if kind != .cursor && kind != .freebuff {
                            ForEach(ModelTier.resolutionOrder, id: \.self) { tier in
                                let label: String = {
                                    if let modelId = model.preferences.agentModels.model(for: kind, tier: tier), !modelId.isEmpty {
                                        return "\(tier.label) (\(modelId))"
                                    }
                                    return tier.label
                                }()
                                Button(label) { model.handoff(from: row.id, to: kind, tier: tier) }
                            }
                        }
                        Button("Default") { model.handoff(from: row.id, to: kind, tier: nil) }
                    }
                }
            }
        }
    }
}

/// One dim word on a row's right edge.
private struct RowNote: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text).font(Theme.mono(Theme.smallSize)).foregroundStyle(color)
    }
}

/// The session menu's restart: a plain item; a submenu naming what it cuts off while the agent is busy; or, when
/// the agent might not come back to the same conversation, a disabled item that says why. No item for a terminal
/// whose agent linkC did not start.
private struct SessionRestartItem: View {
    let id: String
    let agent: AgentKind
    let model: AppModel

    var body: some View {
        switch model.restartState(id) {
        case .available:
            Button(SessionRestart.label(for: agent)) { model.restart(id) }
        case .interrupts(let what):
            Menu(SessionRestart.label(for: agent)) {
                Button(what.action) { model.restart(id, interrupting: true) }
            }
        case .unavailable(let reason):
            Button("Can't restart: \(reason)") {}.disabled(true)
        case .notOffered:
            EmptyView()
        }
    }
}

/// The state words on a session row's right under the pointer: an age that ticks, or a fixed word, which for a
/// session held at work by subagents is how many. A session whose own turn works says nothing: its spinner does.
private struct SessionStatusLabel: View {
    let status: SessionRowStatus

    var body: some View {
        switch status.format {
        case .fixed(let text):
            RowNote(text: text, color: Self.color(status))
        case .age(_, let since):
            TimelineView(AgeTimelineSchedule(since: since)) { context in
                RowNote(text: status.text(now: context.date), color: Self.color(status)).monospacedDigit()
            }
        case .elapsed:
            EmptyView()
        }
    }

    /// A usage limit reads amber like work held up; any other error reads red.
    static func color(_ status: SessionRowStatus) -> Color {
        if status.isRateLimited { return Theme.working }
        return status.tone == .error ? Theme.error : Theme.textTertiary
    }
}

/// A plain terminal in the tree, or among the unfiled ones.
private struct TerminalTreeRow: View {
    let row: ShellRow
    var isNested = false
    let model: AppModel

    /// An agent started in the terminal names itself and what it waits for; a plain one its folder.
    private var help: String {
        guard row.state == .running else { return "View \(row.title)'s last output" }
        guard let agent = row.detectedAgent else { return "Open \(row.title)" }
        let waiting = row.agentActivity?.waitingFor.map { " — waiting: \($0)" } ?? ""
        return "\(agent.displayName) in \(row.title)\(waiting)"
    }

    var body: some View {
        let isRunning = row.state == .running
        let status = TUIGlyph.terminal(row)
        TreeRow(status: status, title: row.displayTitle,
                isSelected: model.treeRowIsSelected(row.id),
                help: help,
                spoken: Text(status.words),
                isNested: isNested,
                action: { model.focus(row.id) }) { hovering in
            HStack(spacing: 4) {
                if hovering {
                    if isRunning {
                        TUITextButton(label: "×", help: "Stop terminal") { model.stopShell(row.id) }
                    } else {
                        TUITextButton(label: "↻", help: "Open a fresh shell in this folder") { model.relaunchShell(row) }
                        TUITextButton(label: "×", help: "Dismiss") { model.dismissShell(row.id) }
                    }
                }
                if !isRunning {
                    // A running terminal has no note; a failed exit's is red, a clean one's dim.
                    RowNote(text: TUIGlyph.terminalNote(row.state), color: Theme.tone(TUIGlyph.terminal(row.state).tone))
                }
            }
        }
        .draggable(LinkCTerminalDrag(id: row.id))
        .contextMenu {
            if let project = model.project(ofTerminal: row.id) {
                OpenBesideItem(id: row.id, project: project, model: model)
            }
            // Unfiling only does something when the folder rule wouldn't refile it right back.
            if let filed = model.sidebarState.terminalProjects[row.id], filed != ProjectPath.canonical(row.cwd) {
                Button("Move out of \(URL(fileURLWithPath: filed).lastPathComponent)") {
                    model.sidebarState.unfile(terminal: row.id)
                }
            }
        }
    }
}

/// Terminals no project owns. Dropping a filed terminal on the header unfiles it.
struct UnfiledTerminalsView: View {
    let unfiled: [ShellRow]
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TUISectionHeader(title: "terminals", weight: .semibold)
                .dropDestination(for: LinkCTerminalDrag.self) { items, _ in
                    guard let id = droppedTerminalID(items, model: model) else { return false }
                    model.sidebarState.unfile(terminal: id)
                    return true
                }
            ForEach(unfiled) { TerminalTreeRow(row: $0, model: model) }
        }
    }
}
