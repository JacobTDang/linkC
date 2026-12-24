import LinkCKit
import SwiftUI

/// Sections stacked top to bottom, each with an even share of the height (`ShellLayout.evenShares`) and a
/// hairline between each two.
struct EvenSections<Section: View>: View {
    let count: Int
    @ViewBuilder let section: (Int) -> Section

    var body: some View {
        GeometryReader { geo in
            let shares = ShellLayout.evenShares(of: geo.size.height, count: count, divider: ShellLayout.divider)
            VStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    if index > 0 { Hairline(axis: .horizontal) }
                    section(index).frame(height: shares[index])
                }
            }
        }
    }
}

/// The left column's sections, stacked top to bottom with a hairline between each two: each as tall as its rows, up
/// to an even share, and the one at `rest` in what is left (`ShellLayout.fittedHeights`).
private struct FittedSections: Layout {
    let rest: Int?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let needs = subviews.indices.map { index in
            index == rest ? nil : subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        }
        var y = bounds.minY
        for (subview, height) in zip(subviews, ShellLayout.fittedHeights(of: bounds.height, needs: needs)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
    }
}

/// One stacked section: its header, when it has a title, stays, and its rows scroll on their own under it with a
/// visible scroll bar when they are taller than the section.
struct StackedSection<Rows: View>: View {
    var title: String? = nil
    var qualifier: String? = nil
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                TUISectionHeader(title: title, weight: .semibold, qualifier: qualifier)
                    .padding(.horizontal, 6)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    rows()
                }
                .font(Theme.mono())
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.visible)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
    }
}

// MARK: - Left column

/// The left column under its title: the project tree, then (with the inspector on the left) the inspector's
/// sections, in the order and with the hiding Settings > Layout saved. The tree takes the height the others leave.
/// It re-reads on the inspector's clock, as `InspectorHost` does; the tree is its own view, so a tick does not
/// draw it again.
struct LeftColumnStack: View {
    let model: AppModel
    let holdsInspector: Bool

    var body: some View {
        if holdsInspector {
            let _ = model.sidebarSignal.signal
            let sessionId = model.panelInspectorSessionId
            let followedState = model.sessions.first { $0.id == sessionId }?.state
            let interval = InspectorContent.refreshInterval(followedState: followedState, visible: model.panelVisible)
            TimelineView(.periodic(from: .now, by: interval)) { context in
                stack(content: model.inspectorContent(for: sessionId, now: context.date), sessionId: sessionId)
            }
        } else {
            ProjectTreeSection(model: model)
        }
    }

    private func stack(content: InspectorContent, sessionId: String?) -> some View {
        let session = model.sessions.first { $0.id == sessionId }
        let project = session.map { model.projectPath(of: $0) } ?? model.currentProject
        let mods = model.modHost?.surfaces(.inspector, project: project) ?? []
        let shown = LeftColumnLayout.shown(LeftColumnLayout.available(content, mods: mods.map(\.id)),
                                           order: model.preferences.leftSectionOrder,
                                           hidden: model.preferences.hiddenLeftSections)
        let open: (String) -> Void = { model.openInspectorRow($0, beside: sessionId, inWindow: false) }
        return FittedSections(rest: shown.firstIndex(of: .tree)) {
            ForEach(shown) { section in
                VStack(spacing: 0) {
                    if section != shown.first { Hairline(axis: .horizontal) }
                    switch section {
                    case .tree:
                        ProjectTreeSection(model: model)
                    case .session:
                        StackedSection(title: "session") { InspectorSessionRows(content: content) }
                    case .usage:
                        StackedSection(title: content.usageTitle) { InspectorUsageRows(content: content) }
                    case .tasks:
                        StackedSection(title: content.tasksTitle) { InspectorTaskRows(content: content, onOpen: open) }
                    case .repo:
                        StackedSection(title: "in this repo", qualifier: InspectorRepoRows.qualifier(content)) {
                            InspectorRepoRows(content: content, onOpen: open)
                        }
                    case .mod(let id):
                        if let surface = mods.first(where: { $0.id == id }) {
                            StackedSection(title: surface.title, qualifier: surface.mod.name) {
                                ModElementView(elements: surface.elements) { model.modHost?.perform($0, in: surface) }
                                    .padding(.horizontal, TUISectionHeader.horizontalInset)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// The project tree: one line per session, unfiled terminals, and with no project open the mods' sidebar
/// blocks. The projects' names are its headings, so it has none of its own. Only `model` goes in, so the
/// inspector's clock above it does not draw it again.
struct ProjectTreeSection: View {
    let model: AppModel

    @State private var inspectingWorkspace: String?

    var body: some View {
        // Observable state re-renders this on its own; the signal covers what is not observable (inbox files,
        // the rate-limit clock).
        let _ = model.sidebarSignal.signal
        let sections = model.sidebarSections()
        StackedSection {
            ForEach(sections.projects) { project in
                ProjectGroupView(project: project, model: model) { inspectingWorkspace = project.path }
            }
            if !sections.unfiled.isEmpty {
                UnfiledTerminalsView(unfiled: sections.unfiled, model: model)
            }
            if model.currentProject == nil {
                ModSidebarBlocks(model: model, project: nil)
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

// MARK: - Mod canvas

/// The right column with the inspector on the left: the mods' `$.canvas.section`s, stacked with even shares,
/// each scrolling; with none, one dim line.
struct ModCanvasView: View {
    let model: AppModel

    static let emptyLine = "no mod draws here — $.canvas.section"

    var body: some View {
        let sections = model.modHost?.surfaces(.canvas, project: model.currentProject) ?? []
        if sections.isEmpty {
            Text(Self.emptyLine)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            EvenSections(count: sections.count) { index in
                let section = sections[index]
                StackedSection(title: section.title, qualifier: section.mod.name) {
                    ModElementView(elements: section.elements) { model.modHost?.perform($0, in: section) }
                        .padding(.horizontal, TUISectionHeader.horizontalInset)
                }
            }
        }
    }
}

/// The hairline on the canvas's left edge: drag it to change the canvas's width, double-click it to return to
/// `ShellLayout.defaultCanvasWidth`. The width is kept between the canvas's floor and half the panel, and saved.
struct CanvasResizeHandle: View {
    let preferences: AppPreferences
    let panelWidth: CGFloat
    /// The width the canvas is drawn at now, already kept in bounds.
    let width: CGFloat

    @State private var startWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
        Hairline(axis: .vertical)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != hovering else { return }
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = startWidth ?? width
                            startWidth = start
                            // The handle is the canvas's left edge: dragging left widens it.
                            preferences.canvasWidth = ShellLayout.canvasWidth(start - drag.translation.width,
                                                                              panelWidth: panelWidth)
                        }
                        .onEnded { _ in startWidth = nil })
                    .onTapGesture(count: 2) { preferences.canvasWidth = ShellLayout.defaultCanvasWidth }
                    .help("Drag to resize the mod canvas; double-click for \(Int(ShellLayout.defaultCanvasWidth)) pt")
            }
            .onDisappear {
                if hovering { NSCursor.pop() }
            }
    }
}
