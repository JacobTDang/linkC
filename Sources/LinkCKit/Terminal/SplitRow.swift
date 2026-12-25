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

    /// A pane for each of the `columns`, from the left: one as wide as its column, the topmost where several are.
    public var columnPanes: [String] {
        switch self {
        case .leaf(let id): return [id]
        case .node(.horizontal, let children, _): return children.flatMap(\.columnPanes)
        case .node(.vertical, let children, _): return children.first { $0.columns == columns }!.columnPanes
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

/// A split laid out as a row in a window. How far it is scrolled is its offset: the points of it left of the
/// `viewport`. Pure value type.
public struct SplitRowLayout: Equatable, Sendable {
    public let tree: SplitTree
    public let gap: Double
    /// The points of the row that show at once between the window's margins.
    public let viewport: Double
    /// The space beside each end of the row. The window shows this much more of a row scrolled away from that end.
    public let margin: Double
    public let length: Double

    public init(tree: SplitTree, gap: Double, viewport: Double, margin: Double) {
        self.tree = tree
        self.gap = gap
        self.viewport = viewport
        self.margin = margin
        length = tree.rowLength(viewport: viewport, gap: gap)
    }

    public var scrolls: Bool { length > viewport + 0.5 }

    public func span(of pane: String) -> ClosedRange<Double>? { tree.span(of: pane, length: length, gap: gap) }

    /// `offset` kept where the row fills its window; 0 for a row that fits.
    public func clamped(_ offset: Double) -> Double { min(max(0, offset), max(0, length - viewport)) }

    /// The points of the row in the window, scrolled to `offset`.
    func window(at offset: Double) -> ClosedRange<Double> { (offset - margin)...(offset + viewport + margin) }

    /// Whether `pane` is whole in the window, give or take a point.
    public func shows(_ pane: String, at offset: Double) -> Bool {
        guard let span = span(of: pane) else { return false }
        let window = window(at: offset)
        return span.lowerBound >= window.lowerBound - 1 && span.upperBound <= window.upperBound + 1
    }

    /// Where the row goes to show `pane` whole: nowhere if it does, else the least way that puts the middle of the gap
    /// beside the pane, or the end of the row, at the window's edge. A pane wider than the window shows from its left
    /// edge. nil for a pane that is not here.
    public func offset(showing pane: String, from offset: Double) -> Double? {
        guard let span = span(of: pane) else { return nil }
        if shows(pane, at: offset) { return clamped(offset) }
        let atLeft = span.lowerBound < 0.5 ? 0 : span.lowerBound - gap / 2 + margin
        let atRight = span.upperBound > length - 0.5 ? length - viewport : span.upperBound + gap / 2 - margin - viewport
        return clamped(min(max(offset, atRight), atLeft))
    }

    /// How many panes reach past each end of the window, scrolled to `offset`.
    public func hidden(at offset: Double) -> (left: Int, right: Int) {
        let spans = tree.leaves.compactMap(span), window = window(at: offset)
        return (spans.count { $0.lowerBound < window.lowerBound - 1 }, spans.count { $0.upperBound > window.upperBound + 1 })
    }

    /// The room `pane`'s title leaves at its ends for the counts of hidden panes, which cover the first and the last
    /// `reach` points of the window.
    public func titleInsets(of pane: String, at offset: Double, reach: Double) -> (leading: Double, trailing: Double) {
        guard let span = span(of: pane) else { return (0, 0) }
        let hidden = hidden(at: offset), window = window(at: offset)
        func inset(_ clear: Double) -> Double { min(max(0, reach - clear), reach) }
        return (hidden.left > 0 ? inset(span.lowerBound - window.lowerBound) : 0,
                hidden.right > 0 ? inset(window.upperBound - span.upperBound) : 0)
    }
}

/// The scroll bar of a row: a dash for each column, all of one length, lit as far as the column is in view. Places on
/// it are in points from its left end. Pure value type.
public struct SplitRowBar: Equatable, Sendable {
    public static let longestDash: Double = 24
    public static let gap: Double = 6

    public let row: SplitRowLayout
    /// The pane each dash stands for.
    public let panes: [String]
    public let dash: Double

    public init(row: SplitRowLayout, room: Double) {
        self.row = row
        panes = row.tree.columnPanes
        let count = Double(panes.count)
        dash = max(1, min(Self.longestDash, (room - (count - 1) * Self.gap) / count))
    }

    public var width: Double { Double(panes.count) * (dash + Self.gap) - Self.gap }

    public func span(ofDash index: Int) -> ClosedRange<Double> {
        let start = Double(index) * (dash + Self.gap)
        return start...(start + dash)
    }

    /// The part of a dash whose part of the row shows, scrolled to `offset`. nil when none does, or less than
    /// a point of the dash.
    public func lit(dash index: Int, at offset: Double) -> ClosedRange<Double>? {
        guard let column = row.span(of: panes[index]) else { return nil }
        let window = row.window(at: offset)
        let from = max(column.lowerBound, window.lowerBound), to = min(column.upperBound, window.upperBound)
        let start = span(ofDash: index).lowerBound, scale = dash / (column.upperBound - column.lowerBound)
        guard (to - from) * scale >= 1 else { return nil }
        return (start + (from - column.lowerBound) * scale)...(start + (to - column.lowerBound) * scale)
    }

    public func pane(at x: Double) -> String { panes[index(at: x)] }

    /// Where a drag along the bar has the row scrolled: what was under the pointer stays there. A drag that began
    /// where nothing is lit has that place in the middle of the window first.
    public func offset(draggedFrom start: Double, to x: Double, startingAt offset: Double) -> Double {
        let held = place(at: start)
        let from = row.window(at: offset).contains(held) ? offset : row.clamped(held - row.viewport / 2)
        return row.clamped(from + place(at: x) - held)
    }

    /// The dash nearest `x`.
    private func index(at x: Double) -> Int {
        max(0, min(panes.count - 1, Int(((x - dash / 2) / (dash + Self.gap)).rounded())))
    }

    /// The point of the row that `x` stands for. From one dash to the next the row goes by at one pace, so a drag does
    /// not stick at the space between them.
    private func place(at x: Double) -> Double {
        let step = dash + Self.gap, x = min(max(0, x), width)
        let index = min(panes.count - 1, Int(x / step))
        guard let column = row.span(of: panes[index]) else { return 0 }
        return column.lowerBound + (x / step - Double(index)) * (column.upperBound - column.lowerBound + row.gap)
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
