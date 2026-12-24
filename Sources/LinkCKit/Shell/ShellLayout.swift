import CoreGraphics

/// What the right column's toggle does at the current width.
public enum InspectorToggle: Equatable, Sendable {
    /// The right column fits beside the center: the toggle flips the saved preference.
    case flipPreference
    /// It does not fit: the toggle opens or closes it as an overlay.
    case flipOverlay
}

/// Where the inspector's sections go (Settings > Layout).
public enum InspectorSide: String, CaseIterable, Sendable, Identifiable {
    /// Stacked in the left column under the project tree; the right column is the mod canvas.
    case left
    /// The right column, as before the canvas; the canvas is off.
    case right

    public var id: String { rawValue }
}

/// The columns the panel shows.
public struct ShellColumns: Equatable, Sendable {
    public enum Placement: Equatable, Sendable { case beside, overlay, hidden }
    /// What the right column (beside the center, or over it) holds.
    public enum RightContent: Equatable, Sendable { case inspector, canvas }

    /// Under the stack breakpoint: one column at a time, swapped with « and ».
    public let stacked: Bool
    /// The left column shows beside the center (never while stacked).
    public let showsLeft: Bool
    /// The inspector's sections stack in the left column under the tree.
    public let leftHoldsInspector: Bool
    public let right: Placement
    public let rightContent: RightContent
    public let rightWidth: CGFloat
    public let rightFits: Bool

    public var toggle: InspectorToggle { rightFits ? .flipPreference : .flipOverlay }
}

/// Which columns show at a panel width. The panel keeps its size; the columns adapt.
public enum ShellLayout {
    public static let leftWidth: CGFloat = 240
    public static let inspectorWidth: CGFloat = 240
    public static let defaultCanvasWidth: CGFloat = 240
    public static let minimumCanvasWidth: CGFloat = 160
    public static let divider: CGFloat = 1
    /// The center's own horizontal padding around the terminal.
    public static let centerPadding: CGFloat = 24
    public static let stackBreakpoint: CGFloat = 600
    public static let minimumTerminalColumns = 80

    /// Whether a right column `rightWidth` points wide fits beside a center `centerWidth` points wide and
    /// leaves its terminal at least `minimumTerminalColumns` columns of `grid`.
    public static func rightFitsBeside(centerWidth: CGFloat, rightWidth: CGFloat, grid: TerminalGrid) -> Bool {
        grid.columns(inViewWidth: centerWidth - rightWidth - divider - centerPadding) >= minimumTerminalColumns
    }

    /// Whether the inspector fits beside a center `centerWidth` points wide.
    public static func inspectorFitsBeside(centerWidth: CGFloat, grid: TerminalGrid) -> Bool {
        rightFitsBeside(centerWidth: centerWidth, rightWidth: inspectorWidth, grid: grid)
    }

    /// The canvas's width in a panel `panelWidth` points wide: the saved `width`, kept between
    /// `minimumCanvasWidth` and half the panel. A panel too narrow for both keeps the floor.
    public static func canvasWidth(_ width: CGFloat, panelWidth: CGFloat) -> CGFloat {
        max(minimumCanvasWidth, min(width, panelWidth / 2))
    }

    /// `leftCollapsed`, `side`, `inspectorOn`, `canvasOn` and `canvasWidth` are the saved choices;
    /// `overlayOpen` is the overlay's own state. With the inspector on the left the right column is the
    /// canvas, and `canvasOn` turns it on; on the right it is the inspector, and `inspectorOn` does. A narrow
    /// panel stacks as it always has, with the inspector as its overlay, whichever side is chosen.
    public static func columns(width: CGFloat, grid: TerminalGrid, leftCollapsed: Bool, overlayOpen: Bool,
                               side: InspectorSide, inspectorOn: Bool, canvasOn: Bool,
                               canvasWidth savedCanvasWidth: CGFloat) -> ShellColumns {
        let stacked = width < stackBreakpoint
        let showsLeft = !stacked && !leftCollapsed
        let holdsCanvas = side == .left && !stacked
        let rightWidth = holdsCanvas ? canvasWidth(savedCanvasWidth, panelWidth: width) : inspectorWidth
        let on = holdsCanvas ? canvasOn : inspectorOn
        let center = width - (showsLeft ? leftWidth + divider : 0)
        let fits = !stacked && rightFitsBeside(centerWidth: center, rightWidth: rightWidth, grid: grid)
        let right: ShellColumns.Placement
        if fits {
            right = on ? .beside : .hidden
        } else {
            right = overlayOpen ? .overlay : .hidden
        }
        return ShellColumns(stacked: stacked, showsLeft: showsLeft, leftHoldsInspector: holdsCanvas, right: right,
                            rightContent: holdsCanvas ? .canvas : .inspector, rightWidth: rightWidth, rightFits: fits)
    }

    /// `total` points shared evenly by `count` sections with a `divider` between each two, in whole points:
    /// the first sections take the points left over. Each share is at least zero.
    public static func evenShares(of total: CGFloat, count: Int, divider: CGFloat) -> [CGFloat] {
        guard count > 0 else { return [] }
        let room = max(0, (total - CGFloat(count - 1) * divider).rounded(.down))
        let share = (room / CGFloat(count)).rounded(.down)
        let extra = Int(room - share * CGFloat(count))
        return (0..<count).map { share + ($0 < extra ? 1 : 0) }
    }

    /// `total` points for sections stacked top to bottom, by the height each needs; nil takes whatever is left (the
    /// project tree). A section gets what it needs up to an even share, and what a short one leaves is shared evenly
    /// by the ones that want more.
    public static func fittedHeights(of total: CGFloat, needs: [CGFloat?]) -> [CGFloat] {
        var heights = [CGFloat](repeating: 0, count: needs.count)
        var open = Array(needs.indices)
        var room = total
        while true {
            let share = room / CGFloat(max(open.count, 1))
            let fitting = open.filter { index in needs[index].map { $0.rounded(.up) <= share } ?? false }
            if fitting.isEmpty { break }
            for index in fitting {
                heights[index] = needs[index]!.rounded(.up)
                room -= heights[index]
            }
            open.removeAll(where: fitting.contains)
        }
        for (index, share) in zip(open, evenShares(of: room, count: open.count, divider: 0)) { heights[index] = share }
        return heights
    }
}
