import AppKit
import LinkCKit
import SwiftUI

/// A line between two panes or columns that resizes them. It takes `thickness` points of the layout, and the pointer
/// gets hold of it some points to either side as well (`before`, `after`), over its neighbours; a line lights up there to show it can be
/// dragged. Dragged, it reports its translation along `axis` in `space`; double-clicked, it asks for the usual sizes
/// back. The pointer shows the resize cursor over it and for the whole drag, even once the pointer has run ahead of a
/// boundary that stopped at a minimum.
struct ResizeHandle: View {
    /// `.horizontal` sits between two children of a row and moves left and right; `.vertical` sits
    /// between two children of a column and moves up and down.
    let axis: SplitAxis
    let thickness: CGFloat
    /// It must be one that a drag does not move.
    let space: CoordinateSpace
    let onDrag: (Double) -> Void
    let onEnd: () -> Void
    let onDoubleClick: () -> Void
    /// Clear of the text beside it: a column's terminal has 12 points of padding.
    var before: CGFloat = 6
    var after: CGFloat = 6

    @State private var hovering = false
    @State private var dragging = false
    /// True while the drag gesture runs. SwiftUI resets it when the gesture ends or is cancelled, and a
    /// cancelled gesture never reaches `onEnded`.
    @GestureState private var inDrag = false
    /// Whether this handle has pushed the resize cursor, so it never pops one it didn't push.
    @State private var pushedCursor = false

    var body: some View {
        Color.clear
            .frame(width: axis == .horizontal ? thickness : nil, height: axis == .vertical ? thickness : nil)
            .overlay { grip }
            // Its reach is over both neighbours, the one drawn after it too.
            .zIndex(1)
    }

    private var grip: some View {
        Rectangle()
            .fill(hovering || dragging ? Theme.ui : .clear)
            .frame(width: axis == .horizontal ? 2 : nil, height: axis == .vertical ? 2 : nil)
            .padding(axis == .horizontal ? .leading : .top, before + thickness / 2 - 1)
            .padding(axis == .horizontal ? .trailing : .bottom, after + thickness / 2 - 1)
            .fixedSize(horizontal: axis == .horizontal, vertical: axis == .vertical)
            .animation(Theme.hoverEase, value: hovering || dragging)
            .contentShape(Rectangle())
            .offset(x: axis == .horizontal ? (after - before) / 2 : 0, y: axis == .vertical ? (after - before) / 2 : 0)
            .onHover { hovering = $0 }
            .gesture(
                // Past a click's jitter, so a double-click evens the panes rather than resizing them first.
                DragGesture(minimumDistance: 3, coordinateSpace: space)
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

/// The line between the center and a column beside it: drag it to change the column's width, double-click it for
/// `usual`. The width is kept in `range`.
struct ColumnDivider: View {
    /// The side of the column it is on: `.trailing` for the left column, `.leading` for the right one.
    let edge: HorizontalEdge
    /// The width the column is drawn at now.
    let width: CGFloat
    let range: ClosedRange<CGFloat>
    let usual: CGFloat
    let help: String
    let onResize: (CGFloat) -> Void

    @State private var startWidth: CGFloat?

    var body: some View {
        ResizeHandle(axis: .horizontal, thickness: ShellLayout.divider, space: .global,
                     onDrag: { distance in
                         let start = startWidth ?? width
                         startWidth = start
                         onResize((start + (edge == .trailing ? distance : -distance)).clamped(to: range))
                     },
                     onEnd: { startWidth = nil },
                     onDoubleClick: { onResize(usual) },
                     // The rail of the user's messages starts right after the left column.
                     before: edge == .trailing ? 9 : 6, after: edge == .trailing ? 2 : 6)
            .background { Hairline(axis: .vertical) }
            .help(help)
            .zIndex(1)
    }
}
