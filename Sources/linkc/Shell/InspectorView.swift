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
                    TUISectionHeader(title: section.title, qualifier: section.qualifier)
                    ModElementView(elements: section.elements) { onModClick($0, section) }
                        .environment(\.modMetersFillTheLine, true)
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

/// A usage line in four columns every line shares: its label, a thin bar, its figure and the wait to its reset. The
/// bar takes the room the words leave, and goes when they leave none. Only the figure is colored.
private struct MeterLine: View {
    let meter: InspectorMeter

    var body: some View {
        Group {
            if let percent = meter.percent {
                // Every label is as wide as the longest, so all the lines keep their bars or none does.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        label.fixedSize()
                        UsageBar(percent: percent)
                            .frame(minWidth: Self.shortestBar, idealWidth: Self.shortestBar, maxWidth: .infinity)
                            .padding(.horizontal, Theme.cellWidth)
                        figures(gap: Theme.cellWidth)
                    }
                    HStack(spacing: 0) {
                        label
                        Spacer(minLength: Self.tightGap)
                        figures(gap: Self.tightGap)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    label
                    Spacer(minLength: Theme.cellWidth)
                    figure
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .help(meter.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meter.name)
        .accessibilityValue(meter.text)
    }

    private static let shortestBar = 3 * Theme.cellWidth
    /// Between the columns of a line with no room for a bar.
    private static let tightGap: CGFloat = 4

    private var label: some View {
        Text(meter.label).foregroundStyle(Theme.textSecondary).lineLimit(1)
    }

    private var figure: some View {
        Text(meter.figure).foregroundStyle(meter.tone.map(Theme.tone) ?? Theme.textSecondary).lineLimit(1)
    }

    /// The figure and the wait, each ending in its own column.
    private func figures(gap: CGFloat) -> some View {
        HStack(spacing: gap) {
            figure.frame(width: CGFloat(meter.columns.figure) * Theme.cellWidth, alignment: .trailing)
            Text(meter.wait ?? "").foregroundStyle(Theme.textTertiary).fixedSize()
                .frame(width: CGFloat(meter.columns.wait) * Theme.cellWidth, alignment: .trailing)
        }
    }
}

/// How much of a window is used: a thin line, bright over the used part.
struct UsageBar: View {
    let percent: Int
    var fill: Color = Theme.textSecondary

    var body: some View {
        Rectangle().fill(Theme.hairline)
            .overlay {
                Rectangle().fill(fill)
                    .scaleEffect(x: CGFloat(min(max(percent, 0), 100)) / 100, anchor: .leading)
            }
            .frame(height: 3)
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
                modSections: model.modHost?.inspectorSections(project: project) ?? [],
                onModClick: { model.modHost?.perform($0, in: $1) }
            ) { id in
                model.openInspectorRow(id, beside: sessionId, inWindow: inWindow)
                afterOpen?()
            }
        }
    }
}
