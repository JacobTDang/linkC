import CoreGraphics

/// What the inspector's toggle does at the current width.
public enum InspectorToggle: Equatable, Sendable {
    /// The inspector fits beside the center: the toggle flips the saved preference.
    case flipPreference
    /// It does not fit: the toggle opens or closes it as an overlay.
    case flipOverlay
}

/// The columns the panel shows.
public struct ShellColumns: Equatable, Sendable {
    public enum Inspector: Equatable, Sendable { case beside, overlay, hidden }

    /// Under the stack breakpoint: one column at a time, swapped with « and ».
    public let stacked: Bool
    /// The left column shows beside the center (never while stacked).
    public let showsLeft: Bool
    public let inspector: Inspector
    public let inspectorFits: Bool

    public var toggle: InspectorToggle { inspectorFits ? .flipPreference : .flipOverlay }
}

/// Which columns show at a panel width. The panel keeps its size; the columns adapt.
public enum ShellLayout {
    public static let leftWidth: CGFloat = 240
    public static let inspectorWidth: CGFloat = 240
    public static let divider: CGFloat = 1
    /// The center's own horizontal padding around the terminal.
    public static let centerPadding: CGFloat = 24
    public static let stackBreakpoint: CGFloat = 600
    public static let minimumTerminalColumns = 80

    /// Whether the inspector fits beside a center `centerWidth` points wide and leaves its terminal at
    /// least `minimumTerminalColumns` columns of `grid`.
    public static func inspectorFitsBeside(centerWidth: CGFloat, grid: TerminalGrid) -> Bool {
        grid.columns(inViewWidth: centerWidth - inspectorWidth - divider - centerPadding) >= minimumTerminalColumns
    }

    /// `leftCollapsed` and `inspectorOn` are the saved choices; `overlayOpen` is the overlay's own state.
    public static func columns(width: CGFloat, grid: TerminalGrid, leftCollapsed: Bool, inspectorOn: Bool,
                               overlayOpen: Bool) -> ShellColumns {
        let stacked = width < stackBreakpoint
        let showsLeft = !stacked && !leftCollapsed
        let center = width - (showsLeft ? leftWidth + divider : 0)
        let fits = !stacked && inspectorFitsBeside(centerWidth: center, grid: grid)
        let inspector: ShellColumns.Inspector
        if fits {
            inspector = inspectorOn ? .beside : .hidden
        } else {
            inspector = overlayOpen ? .overlay : .hidden
        }
        return ShellColumns(stacked: stacked, showsLeft: showsLeft, inspector: inspector, inspectorFits: fits)
    }
}
