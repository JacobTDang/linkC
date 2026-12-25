import LinkCKit
import SwiftUI

/// A project's Split tab: its live split members laid out as the user built them (`SplitTree`), each a
/// full live terminal or a tab a mod drew. A click inside a pane, or on its title row, gives it the keyboard
/// and the bright title; the title row's × takes it out of the split (its session keeps running).
///
/// Panes that do not all fit side by side at a readable width make a row longer than the tab
/// (`SplitTree.rowLength`), which scrolls sideways: a sideways swipe over any pane moves it, and the pane the
/// user goes to scrolls into view (`SplitRowScroller`). Such a row says how many panes are out of sight at each end
/// (`SplitRowCounts`), and has a bar under it (`SplitRowBarView`).
///
/// The gaps between panes are dividers, a thin line down each. Dragging one resizes the two panes or groups either side of
/// it; a double-click evens that row or column out. A member that is not live leaves no hole: the tab
/// shows the stored layout pruned to the live members (`ProjectSplit.liveLayout`).
///
/// A pane that ends leaves the tab up to a second before the model's repair ends the split, so fewer
/// than two live members still render: one fills the pane, none shows a placeholder.
///
/// `host` is the torn-off window this split is drawn in, nil for the panel. A terminal's live view
/// lives in one host only, so a pane whose terminal is hosted elsewhere (its own window, or another
/// window's split) shows a note in place of the terminal and never takes the view.
struct SplitPane: View {
    let model: AppModel
    let project: String
    let host: TornOffItem?
    /// The divider drag in progress: shown live, and stored in the split once, when the drag ends.
    @State private var drag: SplitDrag?
    @State private var position = SplitRowPosition()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let margins = EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12)
    /// The space under a row that scrolls, above its bar.
    private static let marginAboveBar: CGFloat = 4
    static let titleHeight: CGFloat = 16
    /// The space between two panes. Each one is a divider.
    fileprivate static let gap: CGFloat = 6
    /// The split's coordinate space: drags are measured in it, so a divider moving under the pointer
    /// doesn't move the ruler.
    fileprivate static let space = "splitTree"

    var body: some View {
        // Titles and dots read inputs that are not observable (inbox files, the rate-limit clock). They
        // are resolved here, where the signal is read, and handed to the cells as values: a cell's
        // own inputs do not change when the signal publishes, so it would skip its body.
        let _ = model.sidebarSignal.signal
        let state = model.splitPaneState(in: project)
        let hosts = model.hosts(of: state.members)
        let panes = Dictionary(uniqueKeysWithValues: state.members.map {
            ($0, SplitPaneItem(id: $0, title: model.splitPaneTitle($0, titles: state.titles), dot: model.splitPaneDot($0),
                               context: model.splitPaneContext($0), hostedIn: hosts[$0]))
        })
        Group {
            if let shown = state.layout {
                // A drag that outlived its layout (a pane ended mid-drag) fits nothing on screen and is not shown.
                let tree = drag?.tree(over: shown) ?? shown
                let reveal = model.splitReveal(in: project)
                GeometryReader { proxy in
                    let row = SplitRowLayout(tree: tree, gap: Self.gap,
                                             viewport: max(0, proxy.size.width - Self.margins.leading - Self.margins.trailing),
                                             margin: Self.margins.leading)
                    let margins = EdgeInsets(top: Self.margins.top, leading: Self.margins.leading,
                                             bottom: row.scrolls ? Self.marginAboveBar : Self.margins.bottom, trailing: Self.margins.trailing)
                    let height = proxy.size.height - (row.scrolls ? SplitRowBarView.height : 0)
                    VStack(spacing: 0) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            SplitNode(tree: tree, path: [], outer: margins, isTop: true, context: SplitContext(
                                model: model, project: project, host: host, panes: panes, focused: state.focused,
                                row: row, position: position,
                                dragStep: { resize in drag = SplitDrag.step(drag, over: shown, resize) },
                                endDrag: endDrag,
                                even: { path in model.resizeSplit(shown.evening(at: path), in: project) }))
                                .coordinateSpace(.named(Self.space))
                                .frame(width: row.length, height: max(0, height - margins.top - margins.bottom))
                                .background(SplitRowScroller(row: row, position: position, focused: state.focused,
                                                             reveal: reveal, reduceMotion: reduceMotion))
                                .padding(margins)
                        }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        .overlay(alignment: .top) {
                            if row.scrolls { SplitRowCounts(row: row, position: position).padding(.top, margins.top) }
                        }
                        if row.scrolls { SplitRowBarView(row: row, room: row.viewport, position: position) }
                    }
                }
            } else {
                Text("Select a session")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// The drag ended, or its divider went away mid-drag: the split keeps the layout it made, written once
    /// rather than on every step. `resizeSplit` refuses, and logs, a layout of a shape no longer on screen.
    private func endDrag() {
        if let made = drag?.current { model.resizeSplit(made, in: project) }
        drag = nil
    }
}

/// What every node of a split's tree draws with, resolved once per render by `SplitPane`.
private struct SplitContext {
    let model: AppModel
    let project: String
    /// The window this split is drawn in, nil for the panel.
    let host: TornOffItem?
    let panes: [String: SplitPaneItem]
    let focused: String?
    let row: SplitRowLayout
    let position: SplitRowPosition
    /// One step of a divider drag: the resize applied to the layout the drag started from (`SplitDrag.step`).
    let dragStep: ((SplitTree) -> SplitTree) -> Void
    let endDrag: () -> Void
    /// Evens the children of the node at a path, and stores that.
    let even: ([Int]) -> Void
}

/// One node of a split's tree at `path` (child indexes from the root): a pane, or a row or column of
/// children each as large as its share makes it, with a divider in every gap. Children are keyed by
/// their first pane, so a resize keeps every cell and a terminal's view is rebuilt only when its pane moves.
private struct SplitNode: View {
    let tree: SplitTree
    let path: [Int]
    /// How far the lines between this node's children reach past it, to meet the lines and edges around it.
    let outer: EdgeInsets
    /// Whether its panes' titles are on the split's top line, where the counts of hidden panes are.
    let isTop: Bool
    let context: SplitContext

    var body: some View {
        switch tree {
        case .leaf(let id):
            if let pane = context.panes[id] {
                SplitCell(model: context.model, project: context.project, grid: context.host, pane: pane,
                          isFocused: id == context.focused, row: isTop ? context.row : nil, position: context.position)
            }
        case .node(let axis, let children, let shares):
            GeometryReader { proxy in
                let length = Double(axis == .horizontal ? proxy.size.width : proxy.size.height)
                let space = SplitTree.paneSpace(length, count: children.count, gap: Double(SplitPane.gap))
                let stack = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                stack {
                    ForEach(Array(children.enumerated()), id: \.element.firstLeaf) { index, child in
                        if index > 0 {
                            ResizeHandle(axis: axis, thickness: SplitPane.gap, space: .named(SplitPane.space),
                                         onDrag: { distance in
                                             context.dragStep {
                                                 $0.resizing(at: path, divider: index - 1, by: distance, length: length,
                                                             gap: Double(SplitPane.gap))
                                             }
                                         },
                                         onEnd: context.endDrag,
                                         onDoubleClick: { context.even(path) })
                                .background {
                                    Hairline(axis: axis == .horizontal ? .vertical : .horizontal)
                                        .padding(axis == .horizontal ? EdgeInsets(top: -outer.top, leading: 0, bottom: -outer.bottom, trailing: 0)
                                                                     : EdgeInsets(top: 0, leading: -outer.leading, bottom: 0, trailing: -outer.trailing))
                                }
                        }
                        let extent = CGFloat(shares[index] * space)
                        SplitNode(tree: child, path: path + [index], outer: reach(ofChild: index, of: children.count, axis: axis),
                                  isTop: isTop && (axis == .horizontal || index == 0), context: context)
                            .frame(width: axis == .horizontal ? extent : nil, height: axis == .vertical ? extent : nil)
                    }
                }
            }
        }
    }
}

extension SplitNode {
    /// A child's lines reach this node's own edge where the child stands at it, and the middle of the gap elsewhere.
    private func reach(ofChild index: Int, of count: Int, axis: SplitAxis) -> EdgeInsets {
        let gap = SplitPane.gap / 2
        var reach = outer
        if axis == .horizontal {
            if index > 0 { reach.leading = gap }
            if index < count - 1 { reach.trailing = gap }
        } else {
            if index > 0 { reach.top = gap }
            if index < count - 1 { reach.bottom = gap }
        }
        return reach
    }
}

/// What a pane shows beside its terminal, resolved once per render by `SplitPane`.
private struct SplitPaneItem: Identifiable {
    let id: String
    let title: String
    let dot: ProjectDot?
    /// How full its session's context is; nil when there is no figure to show.
    let context: ContextGauge?
    /// The window that holds this terminal's live view, nil for the panel.
    let hostedIn: TornOffItem?
}

/// One pane of the split: a terminal, or a tab a mod drew.
private struct SplitCell: View {
    let model: AppModel
    let project: String
    /// The window this cell's split is drawn in, nil for the panel.
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let isFocused: Bool
    /// The row whose top line this pane's title is on, nil for a pane under another.
    let row: SplitRowLayout?
    let position: SplitRowPosition

    var body: some View {
        let title = SplitCellTitle(row: row, position: position)
        if let surfaceID = ProjectTabs.modSurfaceID(fromTab: pane.id) {
            ModSplitCell(model: model, project: project, grid: grid, pane: pane, surfaceID: surfaceID, isFocused: isFocused, title: title)
        } else if ProjectTabs.isAppTab(pane.id), let app = model.openAppRef(forTab: pane.id, in: project) {
            AppSplitCell(model: model, project: project, grid: grid, pane: pane, app: app, isFocused: isFocused, title: title)
        } else if ProjectTabs.isBrowserTab(pane.id) {
            BrowserSplitCell(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, title: title)
        } else {
            TerminalSplitCell(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, title: title)
        }
    }
}

/// Where a pane's title stands, for the room it leaves the counts of hidden panes.
private struct SplitCellTitle {
    let row: SplitRowLayout?
    let position: SplitRowPosition

    @MainActor func insets(of pane: String) -> (leading: Double, trailing: Double) {
        guard let row, row.scrolls else { return (0, 0) }
        return row.titleInsets(of: pane, at: position.offset, reach: SplitRowCounts.width)
    }
}

/// A pane's title row: its title, its state dot, and on hover the × that takes it out of the split. A click
/// gives the pane the focus; dragged, the pane moves within the split, or leaves it when dropped on the tab strip.
private struct SplitCellTitleRow: View {
    let model: AppModel
    let project: String
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let isFocused: Bool
    let hovering: Bool
    let title: SplitCellTitle

    var body: some View {
        let id = pane.id
        let insets = title.insets(of: id)
        HStack(spacing: 6) {
            Text(pane.title)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(isFocused ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let context = pane.context {
                ContextGaugeView(gauge: context)
            }
            if let dot = pane.dot {
                StateDotView(dot: dot)
            }
            Button { model.removeFromSplit(id, in: project) } label: { RowGlyph(systemName: "xmark") }
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0)
                .animation(Theme.hoverEase, value: hovering)
                .help(ProjectTabs.isModTab(id) ? "Take out of the split (the tab stays)" : "Take out of the split (keeps it running)")
        }
        .frame(height: SplitPane.titleHeight)
        .padding(.leading, 4 + insets.leading)
        .padding(.trailing, 4 + insets.trailing)
        .contentShape(Rectangle())
        .onTapGesture { model.clickSplitPane(id, in: project, grid: grid) }
        .draggable(LinkCTerminalDrag(id: id, fromPane: true))
    }
}

private struct TerminalSplitCell: View {
    let model: AppModel
    let project: String
    /// The window this cell's grid is drawn in, nil for the panel.
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let isFocused: Bool
    let title: SplitCellTitle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let id = pane.id
        // Only the grid that is the terminal's host takes its view; any other shows where it lives.
        let hostedHere = pane.hostedIn == grid
        let session = hostedHere ? model.terminalSession(id) : nil
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering, title: title)
            // Focus reports from inside AppKit's first-responder change, which can run during a
            // view update: hand it to the main actor instead of writing state from there. The weak
            // model breaks the cycle model -> terminals -> session -> view -> these closures. Any pane
            // that takes the keyboard reports focus, one that took it by itself included, so that only
            // moves the selection; a click is the user's pick and opens the pane as a tab would.
            TerminalContainer(session: session, takesFocus: isFocused,
                              entrance: Motion.entrance(model.navigationHistory.lastMove, style: model.navigationHistory.lastStyle, reduceMotion: reduceMotion),
                              onFocus: { [weak model] in Task { @MainActor in model?.focusInSplit(id, in: project) } },
                              onClick: { [weak model] in Task { @MainActor in model?.pickSplitPane(id, in: project) } })
                .overlay {
                    // A window grid's pane hosted by the panel (nil) shows nothing: that only happens once
                    // the split has fewer than two live panes, and the next prune closes this window.
                    if !hostedHere, let elsewhere = pane.hostedIn {
                        WindowedNote(model: model, item: elsewhere, compact: true)
                    }
                }
                // The target stays on a note cell on purpose: a drop only rearranges the grid.
                .terminalDropTarget(model: model, target: id, project: project)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering = $0 }
        .onChange(of: session.map(ObjectIdentifier.init), initial: true) { _, _ in
            TerminalStyle.apply(to: session)
        }
    }
}

/// A pane that shows the project's Browser. Like a terminal, it lives in one host at a time: any other grid
/// shows where it is. A click anywhere in it gives it the split's focus; a terminal dropped on its edge joins
/// the split beside it.
private struct BrowserSplitCell: View {
    let model: AppModel
    let project: String
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let isFocused: Bool
    let title: SplitCellTitle
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering, title: title)
            // Only the grid that is the Browser's host shows it; any other shows where it lives.
            Group {
                if pane.hostedIn == grid {
                    BrowserView(model: model, project: project)
                } else if let elsewhere = pane.hostedIn {
                    WindowedNote(model: model, item: elsewhere, compact: true)
                } else {
                    Color.clear
                }
            }
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.terminalRadius, style: .continuous))
                .simultaneousGesture(TapGesture().onEnded { model.pickSplitPane(pane.id, in: project) })
                .terminalDropTarget(model: model, target: pane.id, project: project)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering = $0 }
    }
}

/// A local app alongside the project's other split panes.
private struct AppSplitCell: View {
    let model: AppModel
    let project: String
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let app: AppModel.AppTabRef
    let isFocused: Bool
    let title: SplitCellTitle
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering, title: title)
            Group {
                if pane.hostedIn == grid {
                    AppTabPane(model: model, app: app)
                } else if let elsewhere = pane.hostedIn {
                    WindowedNote(model: model, item: elsewhere, compact: true)
                } else {
                    Color.clear
                }
            }
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.terminalRadius, style: .continuous))
                .simultaneousGesture(TapGesture().onEnded { model.pickSplitPane(pane.id, in: project) })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering = $0 }
    }
}

/// A pane that shows a mod's tab: what its render drew last, the same view the tab draws full-size, redrawn
/// whenever the mod draws again. A mod draws in every window at once, so unlike a terminal it is never shown
/// as living elsewhere. A click anywhere in it gives it the split's focus (never the selection, which stays on a
/// terminal); a terminal dropped on its edge joins the split beside it.
private struct ModSplitCell: View {
    let model: AppModel
    let project: String
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let surfaceID: String
    let isFocused: Bool
    let title: SplitCellTitle
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering, title: title)
            Group {
                // Read here, so the cell redraws each time the mod draws. A tab its mod no longer draws (it
                // reloads, is turned off or declined) leaves the split at the next prune; until then it says so.
                if let surface = model.modTabSurface(surfaceID: surfaceID, in: project) {
                    ModSurfaceScroll(surface: surface) { model.modHost?.perform($0, in: surface) }
                } else {
                    Text("This mod tab is not drawn now.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.terminalRadius, style: .continuous))
            .simultaneousGesture(TapGesture().onEnded { model.pickSplitPane(pane.id, in: project) })
            .terminalDropTarget(model: model, target: pane.id, project: project)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering = $0 }
    }
}
