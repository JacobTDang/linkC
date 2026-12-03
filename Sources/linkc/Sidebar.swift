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

/// The left column: the project tree with each session's model and activity, unfiled terminals, the
/// attention list, earlier sessions, and the footer. `isSplit`: it sits beside the center, so it can
/// collapse (where `leftColumnCanFold` says it can); in a narrow panel it fills the panel instead.
struct Sidebar: View {
    let model: AppModel
    var isSplit: Bool

    @State private var inspectingWorkspace: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("linkC").font(Theme.mono(weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    .allowsHitTesting(false)
                Spacer()
                if isSplit, model.leftColumnCanFold {
                    TUITextButton(label: "«", help: "Hide the project list") {
                        model.preferences.leftColumnCollapsed = true
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .background(WindowDragHandle().ignoresSafeArea(edges: .top))
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Observable state re-renders this on its own; the signal covers what is not
                    // observable (inbox files, terminal screens, the rate-limit clock).
                    let _ = model.sidebarSignal.signal
                    let sections = model.sidebarSections()
                    TUISectionHeader(title: "projects", qualifier: "\(model.liveSessionCount) live")
                    ForEach(sections.projects) { project in
                        ProjectGroupView(project: project, model: model) { inspectingWorkspace = project.path }
                    }
                    if !sections.unfiled.isEmpty {
                        UnfiledTerminalsView(unfiled: sections.unfiled, model: model)
                    }
                    AttentionSectionView(items: model.attentionItems()) { model.focus($0) }
                    if !model.restorables.isEmpty || !model.restorableShells.isEmpty {
                        EarlierSectionView(model: model)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }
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
        .sheet(isPresented: Binding(
            get: { inspectingWorkspace != nil },
            set: { if !$0 { inspectingWorkspace = nil } }
        )) {
            if let path = inspectingWorkspace {
                ProjectDashboardSheet(workspacePath: path, model: model) { inspectingWorkspace = nil }
            }
        }
    }
}

/// `+ new`: the new-session screen, then a one-click launch for every agent and a plain terminal.
private struct NewMenu: View {
    let model: AppModel

    private static let startable: [AgentKind] = [.claude, .agy, .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .codex]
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

/// A project, then its sessions and filed terminals as a tree while it is open.
private struct ProjectGroupView: View {
    let project: SidebarProject
    let model: AppModel
    let onInspect: () -> Void

    @State private var isTargeted = false

    var body: some View {
        let children = project.sessions.count + project.terminals.count
        VStack(alignment: .leading, spacing: 0) {
            ProjectHeaderRow(
                name: project.name,
                isExpanded: project.isExpanded,
                wantsYou: project.sessions.filter { $0.status.tone == .attention }.count,
                help: (project.path as NSString).abbreviatingWithTildeInPath,
                onToggle: { model.sidebarState.setExpanded(project.path, !project.isExpanded) }
            ) {
                Menu {
                    ForEach(model.preferences.agentModels.enabledPeers, id: \.self) { kind in
                        Button("Add \(kind.displayName)") { model.spawnTeammate(in: project.path, agent: kind) }
                    }
                    Divider()
                    Button("New terminal") { model.newTerminal(in: project.path) }
                    AppsMenuSection(model: model, project: project.path)
                } label: {
                    Text(" + ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Add an agent to \(project.name)")
                Menu {
                    Button("Blackboard & handoff") { onInspect() }
                    Divider()
                    Button("Stop all sessions") {
                        for session in project.sessions { model.stop(session.id) }
                    }
                } label: {
                    Text(" … ").font(Theme.mono()).foregroundStyle(Theme.textSecondary)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More for \(project.name)")
            }
            .overlay {
                if isTargeted { Rectangle().stroke(Theme.ui, lineWidth: 1) }
            }
            .dropDestination(for: LinkCTerminalDrag.self) { items, _ in
                guard let id = droppedTerminalID(items, model: model) else { return false }
                model.sidebarState.file(terminal: id, under: project.path)
                return true
            } isTargeted: { isTargeted = $0 }
            if project.isExpanded {
                ForEach(Array(project.sessions.enumerated()), id: \.element.id) { index, row in
                    SessionTreeRow(row: row, branch: index == children - 1 ? .last : .middle, model: model)
                }
                ForEach(Array(project.terminals.enumerated()), id: \.element.id) { index, row in
                    TerminalTreeRow(row: row,
                                    branch: project.sessions.count + index == children - 1 ? .last : .middle,
                                    model: model)
                }
            }
        }
    }
}

/// A live session in the tree.
private struct SessionTreeRow: View {
    let row: SidebarSessionRow
    let branch: TreeBranch
    let model: AppModel
    @Environment(\.panelVisible) private var panelVisible

    var body: some View {
        let isSelected = row.id == model.selectedId && model.boardProject == nil && model.appTab == nil
        let status = TUIGlyph.session(state: row.state, tone: row.status.tone, limited: row.status.isRateLimited)
        // The action line is read from a terminal screen nothing publishes, so it is re-read once a second
        // while the session works and the panel is on screen.
        let ticks = panelVisible && row.activity?.isWorking == true
        TimelineView(.periodic(from: .now, by: ticks ? 1.0 : 3600.0)) { _ in
            TreeRow(branch: branch, status: status, title: row.title,
                    detail: SessionRowText.detail(model: row.model, activity: model.liveActivity(id: row.id)),
                    isSelected: isSelected,
                    help: "\(row.agentKind.displayName) — \(row.title)",
                    action: { model.focus(row.id) }) { hovering in
                HStack(spacing: 4) {
                    SessionStatusLabel(status: row.status)
                    if hovering {
                        TUITextButton(label: "×", help: "Stop this session") { model.stop(row.id) }
                    }
                }
            }
        }
        .draggable(LinkCTerminalDrag(id: row.id))
        .contextMenu {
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

/// The state words on a session row's right: an age that ticks, or the turn's elapsed time.
private struct SessionStatusLabel: View {
    let status: SessionRowStatus
    @Environment(\.panelVisible) private var panelVisible

    var body: some View {
        switch status.format {
        case .fixed(let text):
            label(text)
        case .age(_, let since):
            TimelineView(AgeTimelineSchedule(since: since)) { context in label(status.text(now: context.date)) }
        case .elapsed(let since):
            TimelineView(.periodic(from: since, by: panelVisible ? 1.0 : 3600.0)) { context in
                label(status.text(now: context.date))
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(Theme.mono(Theme.smallSize))
            .monospacedDigit()
            .foregroundStyle(color)
    }

    /// A usage limit reads amber like work held up; any other error reads red.
    private var color: Color {
        if status.isRateLimited { return Theme.working }
        return status.tone == .error ? Theme.error : Theme.textTertiary
    }
}

/// A plain terminal in the tree, or among the unfiled ones.
private struct TerminalTreeRow: View {
    let row: ShellRow
    let branch: TreeBranch
    let model: AppModel

    var body: some View {
        let isRunning = row.state == .running
        let state = TUIGlyph.terminal(row.state)
        TreeRow(branch: branch, status: .shell, title: row.title,
                titleTone: isRunning ? Theme.textPrimary : Theme.textSecondary,
                isSelected: row.id == model.selectedId,
                help: isRunning ? "Open \(row.title)" : "View \(row.title)'s last output",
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
                if isRunning {
                    TUIGlyphView(status: state)
                } else {
                    // A failed exit shows the red `×` then its note; a clean one only the dim note.
                    if state == .error { TUIGlyphView(status: state) }
                    Text(TUIGlyph.terminalNote(row.state))
                        .font(Theme.mono(Theme.smallSize))
                        .foregroundStyle(Theme.tone(state.tone))
                }
            }
        }
        .draggable(LinkCTerminalDrag(id: row.id))
        .contextMenu {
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
private struct UnfiledTerminalsView: View {
    let unfiled: [ShellRow]
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TUISectionHeader(title: "terminals")
                .dropDestination(for: LinkCTerminalDrag.self) { items, _ in
                    guard let id = droppedTerminalID(items, model: model) else { return false }
                    model.sidebarState.unfile(terminal: id)
                    return true
                }
            ForEach(Array(unfiled.enumerated()), id: \.element.id) { index, row in
                TerminalTreeRow(row: row, branch: index == unfiled.count - 1 ? .last : .middle, model: model)
            }
        }
    }
}

/// What wants you, across projects. Always shown, so the column never jumps.
private struct AttentionSectionView: View {
    let items: [AttentionItem]
    let onOpen: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TUISectionHeader(title: "attention", qualifier: "priority")
            if items.isEmpty {
                Text("all quiet")
                    .font(Theme.mono())
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            } else {
                ForEach(items) { item in
                    AttentionRow(item: item) { onOpen(item.id) }
                }
            }
        }
    }
}

/// Sessions and terminals that ended, collapsed until opened; a row restores on click.
private struct EarlierSectionView: View {
    let model: AppModel

    var body: some View {
        let count = model.restorables.count + model.restorableShells.count
        let isOpen = model.sidebarState.isOpen(.earlier)
        VStack(alignment: .leading, spacing: 0) {
            TUISectionHeader(title: "earlier", qualifier: "\(count)", isOpen: isOpen) {
                model.sidebarState.toggle(.earlier)
            }
            if isOpen {
                ForEach(Array(model.restorables.enumerated()), id: \.element.id) { index, session in
                    EarlierRow(branch: index == count - 1 ? .last : .middle, title: session.title, status: .idle,
                               note: session.endedLabel(now: Date()) ?? "",
                               help: "Restore \(session.agentKind.displayName) in \((session.cwd as NSString).abbreviatingWithTildeInPath)",
                               dismissHelp: "Dismiss",
                               onRestore: { model.restore(session) },
                               onDismiss: { model.dismiss(session) })
                        .contextMenu {
                            ForEach(model.preferences.agentModels.enabledPeers, id: \.self) { kind in
                                Button("Restore as \(kind.displayName)") { model.restore(session, as: kind) }
                            }
                        }
                }
                ForEach(Array(model.restorableShells.enumerated()), id: \.element.id) { index, shell in
                    let actions = RestorableShellActions(shell: shell, model: model)
                    EarlierRow(branch: model.restorables.count + index == count - 1 ? .last : .middle,
                               title: shell.title, status: .shell, note: "", help: actions.restoreHelp,
                               dismissHelp: actions.forgetHelp,
                               onRestore: actions.restore, onDismiss: actions.forget)
                }
                if model.restorables.count > 1 {
                    TUITextButton(label: "restore all", tone: Theme.ui, help: "Restore every previous session") {
                        model.restoreAll()
                    }
                    .padding(.leading, 14)
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

private struct EarlierRow: View {
    let branch: TreeBranch
    let title: String
    let status: TUIStatus
    let note: String
    let help: String
    let dismissHelp: String
    let onRestore: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        TreeRow(branch: branch, status: status, title: title, titleTone: Theme.textSecondary,
                isSelected: false, help: help, action: onRestore) { hovering in
            HStack(spacing: 4) {
                if !note.isEmpty {
                    Text(note).font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
                }
                if hovering { TUITextButton(label: "×", help: dismissHelp, action: onDismiss) }
            }
        }
    }
}
