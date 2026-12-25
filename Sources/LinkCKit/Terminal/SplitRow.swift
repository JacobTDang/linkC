import Foundation

/// A split whose panes do not all fit side by side at a readable width is a row longer than its window, and
/// scrolls sideways. Which pane is where follows from the layout alone, so nothing more is stored.
extension SplitTree {
    /// The width a pane keeps in a row that scrolls, in points: about 60 columns of the terminal's font.
    public static let readablePaneWidth: Double = 480
    /// The narrowest a row makes its panes to fit its window. Below `readablePaneWidth`, so that a row that
    /// nearly fits gives up a few columns of text instead of scrolling by a few points.
    public static let fittingPaneWidth: Double = 440

    /// How many panes stand side by side at the widest place: stacked panes share a column.
    public var columns: Int {
        switch self {
        case .leaf: return 1
        case .node(.horizontal, let children, _): return children.map(\.columns).reduce(0, +)
        case .node(.vertical, let children, _): return children.map(\.columns).max()!
        }
    }

    /// How long the split is laid out in a window `viewport` points wide: the window's own width while its columns
    /// fit there (`fittingPaneWidth`), else as long as giving each a readable width takes. A window narrower than a
    /// readable pane makes each column as wide as itself.
    public func rowLength(viewport: Double, gap: Double) -> Double {
        guard viewport > 0 else { return 0 }
        let count = Double(columns), gaps = (count - 1) * gap
        if count == 1 || viewport >= count * Self.fittingPaneWidth + gaps { return viewport }
        return count * min(Self.readablePaneWidth, viewport) + gaps
    }

    /// Where the pane `id` stands in the split laid out `length` points long, from its left edge. nil for a
    /// pane that is not here.
    public func span(of id: String, length: Double, gap: Double) -> ClosedRange<Double>? {
        switch self {
        case .leaf(let leaf):
            return leaf == id ? 0...length : nil
        case .node(.vertical, let children, _):
            return children.first { $0.contains(id) }?.span(of: id, length: length, gap: gap)
        case .node(.horizontal, let children, let shares):
            let space = Self.paneSpace(length, count: children.count, gap: gap)
            var start = 0.0
            for (child, share) in zip(children, shares) {
                if let span = child.span(of: id, length: share * space, gap: gap) {
                    return (start + span.lowerBound)...(start + span.upperBound)
                }
                start += share * space + gap
            }
            return nil
        }
    }
}

/// How far a split's row is scrolled: the points of it that are left of its window. Pure.
public enum SplitRow {
    /// `offset` kept where the row fills its window; 0 for a row that fits.
    public static func clamped(_ offset: Double, viewport: Double, length: Double) -> Double {
        min(max(0, offset), max(0, length - viewport))
    }

    /// The offset nearest `offset` that shows `pane` whole, or from its left edge when it is wider than the window.
    public static func offset(showing pane: ClosedRange<Double>, from offset: Double, viewport: Double,
                              length: Double) -> Double {
        let end = pane.upperBound - viewport
        return clamped(min(max(offset, end), pane.lowerBound), viewport: viewport, length: length)
    }

    /// Whether `pane` is whole in the window, give or take less than a point.
    public static func shows(_ pane: ClosedRange<Double>, at offset: Double, viewport: Double) -> Bool {
        pane.lowerBound > offset - 1 && pane.upperBound < offset + viewport + 1
    }
}

/// Whose swipe it is over a row that scrolls: a mostly sideways one moves the row, any other is the pane's under
/// the pointer. That is settled once for each swipe, its momentum included, so one that wanders stays where it
/// began. A mouse wheel has no swipes: each turn is judged by itself. Pure value type.
public struct SplitSwipe: Sendable {
    public enum Phase: Sendable {
        /// Fingers came down, or began to move.
        case began
        case going
        /// Fingers lifted; momentum may follow.
        case ended
        case momentum
        /// A turn of a wheel, which belongs to no swipe.
        case wheel
    }

    public struct Step: Sendable {
        public let phase: Phase
        public let deltaX: Double
        public let deltaY: Double

        public init(phase: Phase, deltaX: Double, deltaY: Double) {
            self.phase = phase
            self.deltaX = deltaX
            self.deltaY = deltaY
        }
    }

    public enum Owner: Sendable {
        case row, pane
        /// Not clear yet: keep the step for whoever gets the next one that is.
        case held
    }

    /// Points a swipe covers before its direction counts.
    static let settles = 3.0

    private var owner = Owner.held
    private var travelled = (x: 0.0, y: 0.0)

    public init() {}

    public mutating func take(_ step: Step) -> Owner {
        if step.phase == .wheel { return abs(step.deltaX) > abs(step.deltaY) ? .row : .pane }
        if step.phase == .began {
            owner = .held
            travelled = (0, 0)
        }
        guard owner == .held else { return owner }
        travelled.x += step.deltaX
        travelled.y += step.deltaY
        if max(abs(travelled.x), abs(travelled.y)) >= Self.settles {
            owner = abs(travelled.x) > abs(travelled.y) ? .row : .pane
        } else if step.phase == .ended || step.phase == .momentum {
            owner = .pane
        }
        return owner
    }
}
