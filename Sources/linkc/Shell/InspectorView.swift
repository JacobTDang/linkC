import LinkCKit
import SwiftUI

/// The inspector: the selected session's status, usage, tasks and repo, or every agent's usage
/// and the open tasks. Drawn from an `InspectorContent` alone.
struct InspectorView: View {
    let content: InspectorContent
    /// What mods draw below the built-in sections.
    var modSections: [ModSurface] = []
    var onModClick: (ModActionID, ModSurface) -> Void = { _, _ in }
    let onOpen: (String) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSessionRows(content: content)
                if !content.usage.isEmpty {
                    TUISectionHeader(title: content.usageTitle)
                    InspectorUsageRows(content: content)
                }
                if !content.tasks.isEmpty {
                    TUISectionHeader(title: content.tasksTitle)
                    InspectorTaskRows(content: content, onOpen: onOpen)
                }
                if !content.repo.isEmpty || content.repoProblem != nil {
                    TUISectionHeader(title: "in this repo", qualifier: InspectorRepoRows.qualifier(content))
                    InspectorRepoRows(content: content, onOpen: onOpen)
                }
                ForEach(modSections) { section in
                    TUISectionHeader(title: section.title, qualifier: section.mod.name)
                    ModElementView(elements: section.elements) { onModClick($0, section) }
                        .padding(.horizontal, 6)
                }
            }
            .font(Theme.mono())
            .padding(.horizontal, 6)
            .padding(.bottom, 10)
        }
        .frame(width: ShellLayout.inspectorWidth)
    }
}

/// The session's header and its cache time; nothing with no session.
struct InspectorSessionRows: View {
    let content: InspectorContent

    var body: some View {
        if let header = content.header {
            HeaderBlock(header: header)
        }
        if let cache = content.cache {
            Text(cache).foregroundStyle(Theme.textTertiary).padding(.horizontal, 6)
        }
    }
}

/// Every agent's usage lines.
struct InspectorUsageRows: View {
    let content: InspectorContent

    var body: some View {
        // By position: a meter's id is its label, and two meters can share one.
        ForEach(Array(content.usage.enumerated()), id: \.offset) { MeterLine(meter: $0.element) }
    }
}

/// The session's tasks, or the open tasks across projects.
struct InspectorTaskRows: View {
    let content: InspectorContent
    let onOpen: (String) -> Void

    var body: some View {
        ForEach(content.tasks) { task in
            Line(status: task.status, title: task.title, trailing: task.detail, keepsTrailing: true,
                 isSelected: false, action: task.openId.map { id in { onOpen(id) } })
        }
    }
}

/// The other sessions of the session's repo, and why they can't be listed when they can't.
struct InspectorRepoRows: View {
    let content: InspectorContent
    let onOpen: (String) -> Void

    /// The count beside `in this repo`.
    static func qualifier(_ content: InspectorContent) -> String? {
        content.repo.isEmpty ? nil : "\(content.repo.count)"
    }

    var body: some View {
        ForEach(content.repo) { row in
            Line(status: row.status, title: row.title, trailing: row.detail,
                 isSelected: row.isSelected, action: { onOpen(row.id) })
        }
        if let problem = content.repoProblem {
            Text("× " + problem)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.error)
                .textSelection(.enabled)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
        }
    }
}

private struct HeaderBlock: View {
    let header: InspectorHeader

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 0) {
                TUIStatusMark(status: header.status)
                Text(header.title).fontWeight(.semibold).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 6)
                Text(header.stateText)
                    .foregroundStyle(header.status == .needsYou ? Theme.attention : Theme.textTertiary)
                    .lineLimit(1)
            }
            Text(header.line).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
            if let doing = header.doing {
                Text(doing).foregroundStyle(Theme.textSecondary).lineLimit(2).truncationMode(.tail)
            }
            Text(header.folder).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.head)
        }
        .padding(.horizontal, 6)
        .padding(.top, 10)
    }
}

/// A usage line: its label, its meter and its words. A stale reading dims. The meter is short, to keep every
/// line on one row of the inspector, and the text ends in one right-hand column, so a line with no meter lines
/// up with the rest.
private struct MeterLine: View {
    let meter: InspectorMeter

    var body: some View {
        HStack(spacing: 0) {
            // A label column with a cell to spare; a longer label keeps one. It never wraps: the text on
            // the right gives way first.
            Text(meter.label.padding(toLength: max(8, meter.label.count + 1), withPad: " ", startingAt: 0))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()
            if let percent = meter.percent {
                TUIMeter(percent: percent, cells: 5, fill: fill)
            }
            Spacer(minLength: 1)
            Text(meter.text)
                .foregroundStyle(meter.tone.map(Theme.tone) ?? Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .opacity(meter.isStale ? 0.5 : 1)
        .help(meter.help)
    }

    /// A cap fills red, a window near its limit amber, any other the accent.
    private var fill: Color {
        switch meter.tone {
        case .error: Theme.error
        case .working: Theme.working
        default: Theme.ui
        }
    }
}

/// A task or repo row: glyph, title, dim detail. A row with an action is a button.
private struct Line: View {
    let status: TUIStatus
    let title: String
    let trailing: String
    /// A short trailing word that must stay whole (a task's `→ agy`); a long detail truncates first.
    var keepsTrailing = false
    let isSelected: Bool
    let action: (() -> Void)?

    @State private var hovering = false

    var body: some View {
        let row = HStack(spacing: 0) {
            TUIStatusMark(status: status)
            Text(title).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                .layoutPriority(keepsTrailing ? 0 : 1)
            Spacer(minLength: 6)
            Text(trailing).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.tail)
                .fixedSize(horizontal: keepsTrailing, vertical: false)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .tuiRow(selected: isSelected, hovering: hovering && action != nil)
        .onHover { hovering = $0 }
        .help(title + (trailing.isEmpty ? "" : " — " + trailing))
        if let action {
            Button(action: action) { row }.buttonStyle(.plain)
        } else {
            row
        }
    }
}

/// The inspector with live data. Inbox files and terminal screens are not observable, so it also re-reads
/// on the sidebar's signal, and on a clock: every second while the session it follows is working (what it
/// is doing is read off its screen), else every 15 s while the panel shows.
struct InspectorHost: View {
    let model: AppModel
    /// The session it follows; nil shows every agent.
    let sessionId: String?
    let inWindow: Bool
    /// Runs after a row opens its session: the host's own overlay closes here.
    var afterOpen: (() -> Void)? = nil

    var body: some View {
        let _ = model.sidebarSignal.signal
        let followedState = model.sessions.first { $0.id == sessionId }?.state
        let project = model.sessions.first { $0.id == sessionId }.map { model.projectPath(of: $0) } ?? model.currentProject
        let interval = InspectorContent.refreshInterval(followedState: followedState, visible: model.panelVisible || inWindow)
        TimelineView(.periodic(from: .now, by: interval)) { context in
            InspectorView(
                content: model.inspectorContent(for: sessionId, now: context.date),
                modSections: model.modHost?.surfaces(.inspector, project: project) ?? [],
                onModClick: { model.modHost?.perform($0, in: $1) }
            ) { id in
                model.openInspectorRow(id, beside: sessionId, inWindow: inWindow)
                afterOpen?()
            }
        }
    }
}
