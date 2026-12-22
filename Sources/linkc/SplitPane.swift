import AppKit
import LinkCKit
import SwiftUI

/// A project's Split tab: its live split members laid out as the user built them (`SplitTree`), each a
/// full live terminal or a tab a mod drew. A click inside a pane, or on its title row, gives it the keyboard
/// and the focus outline; the title row's × takes it out of the split (its session keeps running).
///
/// The gaps between panes are dividers. Dragging one resizes the two panes or groups either side of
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
                SplitNode(tree: tree, path: [], context: SplitContext(
                    model: model, project: project, host: host, panes: panes, focused: state.focused,
                    dragStep: { resize in drag = SplitDrag.step(drag, over: shown, resize) },
                    endDrag: endDrag,
                    even: { path in model.resizeSplit(shown.evening(at: path), in: project) }))
                    .coordinateSpace(.named(Self.space))
            } else {
                Text("Select a session")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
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
    let context: SplitContext

    var body: some View {
        switch tree {
        case .leaf(let id):
            if let pane = context.panes[id] {
                SplitCell(model: context.model, project: context.project, grid: context.host, pane: pane,
                          isFocused: id == context.focused)
            }
        case .node(let axis, let children, let shares):
            GeometryReader { proxy in
                let length = Double(axis == .horizontal ? proxy.size.width : proxy.size.height)
                let space = SplitTree.paneSpace(length, count: children.count, gap: Double(SplitPane.gap))
                let stack = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                stack {
                    ForEach(Array(children.enumerated()), id: \.element.firstLeaf) { index, child in
                        if index > 0 {
                            ResizeHandle(axis: axis, space: SplitPane.space,
                                         onDrag: { distance in
                                             context.dragStep {
                                                 $0.resizing(at: path, divider: index - 1, by: distance, length: length,
                                                             gap: Double(SplitPane.gap))
                                             }
                                         },
                                         onEnd: context.endDrag,
                                         onDoubleClick: { context.even(path) })
                        }
                        let extent = CGFloat(shares[index] * space)
                        SplitNode(tree: child, path: path + [index], context: context)
                            .frame(width: axis == .horizontal ? extent : nil, height: axis == .vertical ? extent : nil)
                    }
                }
            }
        }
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

    var body: some View {
        if let surfaceID = ProjectTabs.modSurfaceID(fromTab: pane.id) {
            ModSplitCell(model: model, project: project, grid: grid, pane: pane, surfaceID: surfaceID, isFocused: isFocused)
        } else if ProjectTabs.isAppTab(pane.id), let app = model.openAppRef(forTab: pane.id, in: project) {
            AppSplitCell(model: model, project: project, grid: grid, pane: pane, app: app, isFocused: isFocused)
        } else if ProjectTabs.isBrowserTab(pane.id) {
            BrowserSplitCell(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused)
        } else {
            TerminalSplitCell(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused)
        }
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

    var body: some View {
        let id = pane.id
        HStack(spacing: 6) {
            Text(pane.title)
                .font(.system(size: 11))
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
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture { model.clickSplitPane(id, in: project, grid: grid) }
        .draggable(LinkCTerminalDrag(id: id, fromPane: true))
    }
}

/// The focus outline every pane draws, in the accent colour while it has the split's focus.
private struct SplitFocusOutline: View {
    let isFocused: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.terminalRadius, style: .continuous)
            .stroke(Theme.accent.opacity(isFocused ? 0.55 : 0), lineWidth: 1)
            .animation(Theme.hoverEase, value: isFocused)
            .allowsHitTesting(false)
    }
}

private struct TerminalSplitCell: View {
    let model: AppModel
    let project: String
    /// The window this cell's grid is drawn in, nil for the panel.
    let grid: TornOffItem?
    let pane: SplitPaneItem
    let isFocused: Bool
    @State private var hovering = false

    var body: some View {
        let id = pane.id
        // Only the grid that is the terminal's host takes its view; any other shows where it lives.
        let hostedHere = pane.hostedIn == grid
        let session = hostedHere ? model.terminalSession(id) : nil
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering)
            // Focus reports from inside AppKit's first-responder change, which can run during a
            // view update: hand it to the main actor instead of writing state from there. The weak
            // model breaks the cycle model -> terminals -> session -> view -> these closures. Any pane
            // that takes the keyboard reports focus, one that took it by itself included, so that only
            // moves the selection; a click is the user's pick and opens the pane as a tab would.
            TerminalContainer(session: session, takesFocus: isFocused,
                              onFocus: { [weak model] in Task { @MainActor in model?.focusInSplit(id, in: project) } },
                              onClick: { [weak model] in Task { @MainActor in model?.pickSplitPane(id, in: project) } })
                .overlay {
                    // A window grid's pane hosted by the panel (nil) shows nothing: that only happens once
                    // the split has fewer than two live panes, and the next prune closes this window.
                    if !hostedHere, let elsewhere = pane.hostedIn {
                        WindowedNote(model: model, item: elsewhere, compact: true)
                    }
                }
                .overlay { SplitFocusOutline(isFocused: isFocused) }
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
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering)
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
                .overlay { SplitFocusOutline(isFocused: isFocused) }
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
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering)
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
                .overlay { SplitFocusOutline(isFocused: isFocused) }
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
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            SplitCellTitleRow(model: model, project: project, grid: grid, pane: pane, isFocused: isFocused, hovering: hovering)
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
            .overlay { SplitFocusOutline(isFocused: isFocused) }
            .terminalDropTarget(model: model, target: pane.id, project: project)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering = $0 }
    }
}

/// A gap between panes that resizes them. Dragged, it reports its translation along `axis` in the
/// split's coordinate space `space`; double-clicked, it asks for the even sizes back. The pointer shows the
/// resize cursor over it and for the whole drag, even once the pointer has run ahead of a boundary that
/// stopped at a minimum.
private struct ResizeHandle: View {
    /// `.horizontal` sits between two children of a row and moves left and right; `.vertical` sits
    /// between two children of a column and moves up and down.
    let axis: SplitAxis
    let space: String
    let onDrag: (Double) -> Void
    let onEnd: () -> Void
    let onDoubleClick: () -> Void
    @State private var hovering = false
    @State private var dragging = false
    /// True while the drag gesture runs. SwiftUI resets it when the gesture ends or is cancelled, and a
    /// cancelled gesture never reaches `onEnded`.
    @GestureState private var inDrag = false
    /// Whether this handle has pushed the resize cursor, so it never pops one it didn't push.
    @State private var pushedCursor = false

    var body: some View {
        Color.clear
            .frame(width: axis == .horizontal ? SplitPane.gap : nil, height: axis == .vertical ? SplitPane.gap : nil)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                // Past a click's jitter, so a double-click evens the panes rather than resizing them first.
                DragGesture(minimumDistance: 3, coordinateSpace: .named(space))
                    .updating($inDrag) { _, running, _ in running = true }
                    .onChanged { value in
                        dragging = true
                        onDrag(Double(axis == .horizontal ? value.translation.width : value.translation.height))
                    }
                    .onEnded { _ in
                        dragging = false
                        onEnd()
                    })
            .onTapGesture(count: 2, perform: onDoubleClick)
            .onChange(of: hovering || dragging) { _, wanted in showCursor(wanted) }
            .onChange(of: inDrag) { _, running in
                // A cancelled gesture ends its drag here. After a normal end `onEnded` has cleared
                // `dragging` (or will, and then finds nothing left to store), so the split is written once.
                if !running, dragging {
                    dragging = false
                    onEnd()
                }
            }
            .onDisappear {
                // SwiftUI doesn't end a gesture whose view goes away (its pane ended): end the drag here,
                // or its sizes would linger.
                if dragging {
                    dragging = false
                    onEnd()
                }
                showCursor(false)
            }
    }

    private func showCursor(_ show: Bool) {
        guard show != pushedCursor else { return }
        if show {
            (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
        } else {
            NSCursor.pop()
        }
        pushedCursor = show
    }
}
