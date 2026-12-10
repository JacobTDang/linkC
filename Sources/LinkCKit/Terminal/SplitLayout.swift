import CoreGraphics

/// Which edge of a pane a terminal was dropped on.
public enum SplitEdge: String, Codable, Sendable, CaseIterable {
    case left, right, top, bottom
}

/// How many panes a split holds, and which edge of a pane a drop lands on. Pure.
public enum SplitLayout {
    /// The most panes a split holds.
    public static let maxPanes = 8

    /// The edge of a `size` pane nearest `point` (origin top-left), measured as a fraction of the
    /// pane's width or height so a wide pane doesn't favour top and bottom.
    public static func edge(at point: CGPoint, in size: CGSize) -> SplitEdge {
        let x = size.width > 0 ? point.x / size.width : 0.5
        let y = size.height > 0 ? point.y / size.height : 0.5
        let distances: [(SplitEdge, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
        return distances.min { $0.1 < $1.1 }!.0
    }
}
