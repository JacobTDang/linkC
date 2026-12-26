import Foundation

/// How a node of a `SplitTree` lays out its children: `.horizontal` side by side, left to right;
/// `.vertical` stacked, top to bottom.
public enum SplitAxis: String, Codable, Sendable {
    case horizontal, vertical

    /// A drop on the left or right edge splits side by side; one on the top or bottom stacks.
    public init(splitting edge: SplitEdge) {
        self = edge == .left || edge == .right ? .horizontal : .vertical
    }
}

/// A project's split as the user built it: each pane a leaf naming its terminal, each node a row or
/// column of two or more children with each child's share of the node's space. Shares are positive
/// fractions that add up to 1. A drop on a pane's edge splits that pane; a pane taken out leaves its
/// siblings its room. Pure value type.
public indirect enum SplitTree: Equatable, Sendable {
    case leaf(String)
    case node(axis: SplitAxis, children: [SplitTree], shares: [Double])

    /// The narrowest a pane gets, in points: the smallest a terminal stays usable at.
    public static let minPaneWidth: Double = 120
    /// The shortest a pane gets, in points.
    public static let minPaneHeight: Double = 80
    /// How far a stored share list may add up away from 1 and still be read.
    static let tolerance = 0.001

    /// The terminals, depth first and left to right: the order a reader meets the panes in.
    public var leaves: [String] {
        switch self {
        case .leaf(let id): return [id]
        case .node(_, let children, _): return children.flatMap(\.leaves)
        }
    }

    /// The first pane's terminal. Siblings never share a leaf, so it tells them apart.
    public var firstLeaf: String {
        switch self {
        case .leaf(let id): return id
        case .node(_, let children, _): return children[0].firstLeaf
        }
    }

    public func contains(_ id: String) -> Bool {
        switch self {
        case .leaf(let leaf): return leaf == id
        case .node(_, let children, _): return children.contains { $0.contains(id) }
        }
    }

    /// The even grid older builds showed: one row of two; for more, a top row of half the panes
    /// (rounded up) over a row of the rest. nil for no members.
    public static func grid(_ members: [String]) -> SplitTree? {
        grid(members, rowShares: nil, columnShares: nil)
    }

    /// The old grid with the shares an older build stored for it; nil shares are even. The caller checks
    /// that the shares fit the grid's rows.
    static func grid(_ members: [String], rowShares: [Double]?, columnShares: [[Double]]?) -> SplitTree? {
        let rows = gridRows(for: members.count)
        guard !rows.isEmpty else { return nil }
        var start = 0
        let trees = rows.enumerated().map { index, width -> SplitTree in
            defer { start += width }
            let ids = members[start..<(start + width)].map(SplitTree.leaf)
            guard ids.count > 1 else { return ids[0] }
            return .node(axis: .horizontal, children: ids, shares: columnShares?[index] ?? evenShares(ids.count))
        }
        guard trees.count > 1 else { return trees[0] }
        return .node(axis: .vertical, children: trees, shares: rowShares ?? evenShares(trees.count))
    }

    /// Panes per row of the old grid, top to bottom: 1 → [1], 2 → [2], 3 → [2, 1] … 8 → [4, 4].
    static func gridRows(for count: Int) -> [Int] {
        guard count > 2 else { return count > 0 ? [count] : [] }
        let top = (count + 1) / 2
        return [top, count - top]
    }

    // MARK: - Changing the panes

    /// `id` dropped on `edge` of the pane `target`, on the side it was dropped on. Where nothing splits that way
    /// yet, `target`'s place becomes a node of the two, half each. A column gives `id` half of `target`'s share,
    /// and its other panes keep theirs. A row gives it the share of one column more, and the panes there keep
    /// their proportions: a row that scrolls grows by that column (`rowLength`), so none of them gets narrower. So
    /// does a row around the node that takes it: its child there widens by the column.
    public func inserting(_ id: String, onto target: String, edge: SplitEdge) -> SplitTree {
        precondition(contains(target) && !contains(id), "can't drop \(id) on \(target) in \(leaves)")
        let axis = SplitAxis(splitting: edge)
        let before = edge == .left || edge == .top
        switch self {
        case .leaf:
            return .node(axis: axis, children: before ? [.leaf(id), self] : [self, .leaf(id)], shares: [0.5, 0.5])
        case .node(let nodeAxis, var children, var shares):
            let index = children.firstIndex { $0.contains(target) }!
            if nodeAxis == axis, children[index] == .leaf(target) {
                let at = before ? index : index + 1
                if axis == .horizontal { return addingColumn(id, at: at) }
                let half = shares[index] / 2
                shares[index] = half
                children.insert(.leaf(id), at: at)
                shares.insert(half, at: at)
            } else {
                let was = children[index]
                children[index] = was.inserting(id, onto: target, edge: edge)
                if nodeAxis == .horizontal {
                    shares[index] *= Double(children[index].columns) / Double(was.columns)
                    let total = shares.reduce(0, +)
                    shares = shares.map { $0 / total }
                }
            }
            return .node(axis: nodeAxis, children: children, shares: shares)
        }
    }

    /// `id` at the right end of the whole split, as one more column of it.
    public func appending(_ id: String) -> SplitTree {
        precondition(!contains(id), "\(id) is already in \(leaves)")
        if case .node(.horizontal, let children, _) = self { return addingColumn(id, at: children.count) }
        return SplitTree.node(axis: .horizontal, children: [self], shares: [1]).addingColumn(id, at: 1)
    }

    /// This row with `id` as its child `index`, one column wide; the others share the rest as they did.
    private func addingColumn(_ id: String, at index: Int) -> SplitTree {
        guard case .node(.horizontal, var children, var shares) = self else { preconditionFailure("\(self) is no row") }
        let count = Double(columns)
        shares = shares.map { $0 * count / (count + 1) }
        children.insert(.leaf(id), at: index)
        shares.insert(1 / (count + 1), at: index)
        return .node(axis: .horizontal, children: children, shares: shares)
    }

    /// Only the panes in `ids`. A node left with one child gives its place to that child, and a child
    /// that splits the way its parent does joins it. The siblings of a pane taken out share its room in
    /// the proportions they had, so every pane left keeps its size relative to its neighbours. In a row, a child
    /// left with fewer columns gets narrower by them, as it got wider when they came. nil when no pane is left.
    public func pruned(to ids: Set<String>) -> SplitTree? {
        filtered { ids.contains($0) }
    }

    /// The panes `keep` keeps, asked in reading order, pruned as `pruned(to:)` prunes.
    func filtered(_ keep: (String) -> Bool) -> SplitTree? {
        switch self {
        case .leaf(let id):
            return keep(id) ? self : nil
        case .node(let axis, let children, let shares):
            let kept = zip(children, shares).compactMap { child, share in
                child.filtered(keep).map { ($0, share * child.columnsLeft(in: $0, along: axis)) }
            }
            guard kept.count > 1 else { return kept.first?.0 }
            // Nothing under this node changed: its shares stand exactly as they are.
            if kept.map(\.0) == children { return self }
            let total = kept.map(\.1).reduce(0, +)
            var outChildren: [SplitTree] = []
            var outShares: [Double] = []
            for (child, share) in kept {
                if case .node(axis, let grandchildren, let grandShares) = child {
                    outChildren += grandchildren
                    outShares += grandShares.map { $0 * share / total }
                } else {
                    outChildren.append(child)
                    outShares.append(share / total)
                }
            }
            return .node(axis: axis, children: outChildren, shares: outShares)
        }
    }

    /// How much of its width in a row this child of it keeps, now pruned to `left`: a column's part for each column
    /// left. All of its height in a column.
    private func columnsLeft(in left: SplitTree, along axis: SplitAxis) -> Double {
        axis == .horizontal ? Double(left.columns) / Double(columns) : 1
    }

    /// This tree with the shares of `shown`, a resized copy of `pruned(to: ids)`. The panes not in `ids`
    /// keep their place and their share; the ones shown take the sizes `shown` gave them.
    public func grafting(_ shown: SplitTree, keeping ids: Set<String>) -> SplitTree {
        if leaves.allSatisfy(ids.contains) { return shown }
        guard case .node(let axis, let children, let shares) = self else { return self }
        let pruned = children.map { $0.pruned(to: ids) }
        let survivors = pruned.indices.filter { pruned[$0] != nil }
        var nextChildren = children
        var nextShares = shares
        guard survivors.count > 1 else {
            // This node collapsed into its one child when pruned: `shown` is that child.
            if let only = survivors.first { nextChildren[only] = children[only].grafting(shown, keeping: ids) }
            return .node(axis: axis, children: nextChildren, shares: nextShares)
        }
        guard case .node(axis, let shownChildren, let shownShares) = shown else {
            preconditionFailure("\(shown) is not a pruned copy of \(self)")
        }
        let survivorsTotal = survivors.map { shares[$0] }.reduce(0, +)
        var cursor = 0
        var shownTotal = 0.0
        for index in survivors {
            // A child that splits the way this node does was flattened into it: it takes a run of `shown`'s children.
            let count: Int
            if case .node(axis, let grandchildren, _) = pruned[index]! { count = grandchildren.count } else { count = 1 }
            let run = cursor..<(cursor + count)
            let runTotal = shownShares[run].reduce(0, +)
            let sub = count == 1 ? shownChildren[cursor]
                : .node(axis: axis, children: Array(shownChildren[run]), shares: shownShares[run].map { $0 / runTotal })
            nextChildren[index] = children[index].grafting(sub, keeping: ids)
            // Pruning narrowed a child that lost columns: here it has them.
            nextShares[index] = runTotal / children[index].columnsLeft(in: pruned[index]!, along: axis)
            shownTotal += nextShares[index]
            cursor += count
        }
        for index in survivors { nextShares[index] *= survivorsTotal / shownTotal }
        return .node(axis: axis, children: nextChildren, shares: nextShares)
    }

    // MARK: - Sizes

    /// The divider between child `divider` and child `divider + 1` of the node at `path` (child indexes
    /// from the root) moved `distance` points (positive is right or down), in a node `length` points long
    /// along its axis with `gap` points between two children. Only those two children change: this is for a column, whose
    /// height is its window's; a row gets longer instead (`SplitRowLayout.widening`). The divider
    /// stops where either would fall below its `minimumLength`, and does not move when the two together
    /// hold less than both minimums.
    public func resizing(at path: [Int], divider: Int, by distance: Double, length: Double, gap: Double) -> SplitTree {
        guard case .node(let axis, var children, let shares) = self else {
            preconditionFailure("no node at \(path) in \(self)")
        }
        guard let first = path.first else {
            precondition(divider >= 0 && divider + 1 < children.count, "no divider \(divider) in a node of \(children.count)")
            let space = Self.paneSpace(length, count: children.count, gap: gap)
            guard let moved = Self.moving(shares, boundary: divider, by: distance, length: space,
                                          minimums: (children[divider].minimumLength(along: axis, gap: gap),
                                                     children[divider + 1].minimumLength(along: axis, gap: gap)))
            else { return self }
            return .node(axis: axis, children: children, shares: moved)
        }
        precondition(children.indices.contains(first), "no child \(first) in a node of \(children.count)")
        children[first] = children[first].resizing(at: Array(path.dropFirst()), divider: divider, by: distance,
                                                   length: length, gap: gap)
        return .node(axis: axis, children: children, shares: shares)
    }

    /// The node at `path` with its children back to the same size, or in a row with nested ones, its columns.
    public func evening(at path: [Int]) -> SplitTree {
        guard case .node(let axis, var children, let shares) = self else { preconditionFailure("no node at \(path) in \(self)") }
        guard let first = path.first else {
            let widths = children.map { axis == .horizontal ? Double($0.columns) : 1 }, total = widths.reduce(0, +)
            return .node(axis: axis, children: children, shares: widths.map { $0 / total })
        }
        precondition(children.indices.contains(first), "no child \(first) in a node of \(children.count)")
        children[first] = children[first].evening(at: Array(path.dropFirst()))
        return .node(axis: axis, children: children, shares: shares)
    }

    /// The fewest points this tree fits in along `axis`: a pane's minimum, the sum of its children's
    /// and their gaps along the axis a node splits, and its largest child's across it.
    public func minimumLength(along axis: SplitAxis, gap: Double) -> Double {
        switch self {
        case .leaf:
            return axis == .horizontal ? Self.minPaneWidth : Self.minPaneHeight
        case .node(let nodeAxis, let children, _):
            let lengths = children.map { $0.minimumLength(along: axis, gap: gap) }
            guard nodeAxis == axis else { return lengths.max()! }
            return lengths.reduce(0, +) + gap * Double(children.count - 1)
        }
    }

    /// Whether `other` has the same panes in the same nodes, whatever their shares.
    public func hasSameShape(as other: SplitTree) -> Bool {
        switch (self, other) {
        case (.leaf(let a), .leaf(let b)):
            return a == b
        case (.node(let axis, let children, _), .node(let otherAxis, let otherChildren, _)):
            return axis == otherAxis && children.count == otherChildren.count
                && zip(children, otherChildren).allSatisfy { $0.hasSameShape(as: $1) }
        default:
            return false
        }
    }

    /// The points `length` leaves for `count` children once the `gap` between each two is taken out.
    /// Never negative.
    public static func paneSpace(_ length: Double, count: Int, gap: Double) -> Double {
        max(0, length - gap * Double(max(0, count - 1)))
    }

    static func evenShares(_ count: Int) -> [Double] {
        Array(repeating: 1 / Double(count), count: count)
    }

    /// `shares` with the boundary after share `boundary` moved `distance` points along `length`, so that
    /// neither neighbour falls below its minimum. nil when the two together hold less than both minimums.
    private static func moving(_ shares: [Double], boundary: Int, by distance: Double, length: Double,
                               minimums: (Double, Double)) -> [Double]? {
        let pair = (shares[boundary] + shares[boundary + 1]) * length
        guard length > 0, pair >= minimums.0 + minimums.1 else { return nil }
        let first = min(max(shares[boundary] * length + distance, minimums.0), pair - minimums.1)
        var next = shares
        next[boundary] = first / length
        next[boundary + 1] = (pair - first) / length
        return next
    }

    /// Positive fractions that add up to 1, within `tolerance`.
    static func isShareList(_ shares: [Double]) -> Bool {
        shares.allSatisfy { $0 > 0 && $0.isFinite } && abs(shares.reduce(0, +) - 1) <= tolerance
    }
}

extension SplitTree: Codable {
    private enum CodingKeys: String, CodingKey { case leaf, axis, children, shares }

    /// A stored tree is read only when it describes a layout: a leaf names a terminal, and a node holds
    /// two or more children with one share each, positive and adding up to 1 within `tolerance`, and none
    /// of them a node that splits the same way.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try container.decodeIfPresent(String.self, forKey: .leaf) {
            guard !id.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey: .leaf, in: container, debugDescription: "a pane names no terminal")
            }
            self = .leaf(id)
            return
        }
        let axis = try container.decode(SplitAxis.self, forKey: .axis)
        let children = try container.decode([SplitTree].self, forKey: .children)
        let shares = try container.decode([Double].self, forKey: .shares)
        guard children.count >= 2, shares.count == children.count, Self.isShareList(shares) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "\(children.count) children with shares \(shares) don't describe a split"))
        }
        // Inserting and pruning never nest a node in one that splits the same way; pruning relies on it.
        guard !children.contains(where: { if case .node(axis, _, _) = $0 { true } else { false } }) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "a \(axis) node holds a \(axis) node"))
        }
        self = .node(axis: axis, children: children, shares: shares)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .leaf(let id):
            try container.encode(id, forKey: .leaf)
        case .node(let axis, let children, let shares):
            try container.encode(axis, forKey: .axis)
            try container.encode(children, forKey: .children)
            try container.encode(shares, forKey: .shares)
        }
    }
}
