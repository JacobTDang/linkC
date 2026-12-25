import XCTest
@testable import LinkCKit

final class SplitTreeTests: XCTestCase {
    private let accuracy = 1e-9

    private func row(_ ids: String..., shares: [Double]? = nil) -> SplitTree {
        .node(axis: .horizontal, children: ids.map(SplitTree.leaf), shares: shares ?? even(ids.count))
    }

    private func even(_ count: Int) -> [Double] { Array(repeating: 1 / Double(count), count: count) }

    private func shares(_ tree: SplitTree?) -> [Double] {
        guard case .node(_, _, let shares) = tree else { return [] }
        return shares
    }

    // MARK: - Reading a tree

    func testLeavesReadDepthFirstLeftToRight() {
        let tree = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.5, 0.5])
        XCTAssertEqual(tree.leaves, ["A", "B", "C"])
        XCTAssertEqual(tree.firstLeaf, "A")
        XCTAssertTrue(tree.contains("C"))
        XCTAssertFalse(tree.contains("Z"))
    }

    /// The grid older builds showed: 2 → one row, 3 → two over one, 5 → three over two.
    func testTheOldGridAsATree() {
        XCTAssertNil(SplitTree.grid([]))
        XCTAssertEqual(SplitTree.grid(["A"]), .leaf("A"))
        XCTAssertEqual(SplitTree.grid(["A", "B"]), row("A", "B"))
        XCTAssertEqual(SplitTree.grid(["A", "B", "C"]),
                       .node(axis: .vertical, children: [row("A", "B"), .leaf("C")], shares: [0.5, 0.5]))
        XCTAssertEqual(SplitTree.grid(["A", "B", "C", "D", "E"]),
                       .node(axis: .vertical, children: [row("A", "B", "C"), row("D", "E")], shares: [0.5, 0.5]))
    }

    // MARK: - Inserting

    func testDroppingOnASingleLeafSplitsItTowardsTheEdge() {
        let a = SplitTree.leaf("A")
        XCTAssertEqual(a.inserting("B", onto: "A", edge: .right), row("A", "B"))
        XCTAssertEqual(a.inserting("B", onto: "A", edge: .left), row("B", "A"))
        XCTAssertEqual(a.inserting("B", onto: "A", edge: .top),
                       .node(axis: .vertical, children: [.leaf("B"), .leaf("A")], shares: [0.5, 0.5]))
        XCTAssertEqual(a.inserting("B", onto: "A", edge: .bottom),
                       .node(axis: .vertical, children: [.leaf("A"), .leaf("B")], shares: [0.5, 0.5]))
    }

    /// One large pane on top, two side by side below it: drop B under A, then C right of B.
    func testOneLargePaneOverTwo() {
        let tree = SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom).inserting("C", onto: "B", edge: .right)
        XCTAssertEqual(tree, .node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.5, 0.5]))
    }

    /// A tall pane on the left, two stacked on the right.
    func testATallPaneBesideTwoStacked() {
        let tree = SplitTree.leaf("A").inserting("B", onto: "A", edge: .right).inserting("C", onto: "B", edge: .bottom)
        XCTAssertEqual(tree, .node(axis: .horizontal, children: [
            .leaf("A"), .node(axis: .vertical, children: [.leaf("B"), .leaf("C")], shares: [0.5, 0.5]),
        ], shares: [0.5, 0.5]))
    }

    /// A pane added to a row takes an even share, and the others give it in proportion: the row grows by one
    /// column when it scrolls, so each of them keeps its width.
    func testAPaneAddedToARowTakesAnEvenShareAndTheOthersKeepTheirProportions() {
        let tree = row("A", "B", shares: [0.7, 0.3])
        for (edge, target, order) in [(SplitEdge.right, "A", ["A", "C", "B"]), (.left, "B", ["A", "C", "B"]), (.right, "B", ["A", "B", "C"])] {
            let made = tree.inserting("C", onto: target, edge: edge)
            XCTAssertEqual(made.leaves, order)
            let widths = Dictionary(uniqueKeysWithValues: zip(made.leaves, shares(made)))
            XCTAssertEqual(widths["C"]!, 1 / 3, accuracy: accuracy)
            XCTAssertEqual(widths["A"]!, 0.7 * 2 / 3, accuracy: accuracy)
            XCTAssertEqual(widths["B"]!, 0.3 * 2 / 3, accuracy: accuracy)
        }
    }

    /// Even is by columns: beside a pane and a column two panes wide, the new one is the fourth column.
    func testAnEvenShareCountsTheColumnsOfNestedRows() {
        let tree = SplitTree.node(axis: .horizontal, children: [
            .leaf("A"), .node(axis: .vertical, children: [.leaf("B"), row("C", "D")], shares: [0.5, 0.5]),
        ], shares: [0.5, 0.5])
        XCTAssertEqual(shares(tree.inserting("E", onto: "A", edge: .left)), [0.25, 0.375, 0.375])
    }

    /// The row grows by a column for a pane added deep in it, and the room goes to the child that got the column.
    func testAPaneAddedToANestedRowWidensItsColumnOnly() {
        let column = SplitTree.node(axis: .vertical, children: [.leaf("A"), .leaf("B")], shares: [0.5, 0.5])
        let tree = SplitTree.node(axis: .horizontal, children: [.leaf("X"), column], shares: [0.5, 0.5])
        let wider = tree.inserting("C", onto: "A", edge: .right)
        XCTAssertEqual(shares(wider)[0], 1.0 / 3, accuracy: accuracy)
        XCTAssertEqual(shares(wider)[1], 2.0 / 3, accuracy: accuracy)
        XCTAssertEqual(shares(tree.inserting("C", onto: "A", edge: .bottom)), [0.5, 0.5], "stacked, it adds no column")
    }

    func testAPaneTakenOutOfANestedRowNarrowsItsColumnOnly() throws {
        let column = SplitTree.node(axis: .vertical, children: [row("A", "B"), .leaf("C")], shares: [0.5, 0.5])
        let tree = SplitTree.node(axis: .horizontal, children: [column, .leaf("D")], shares: [2.0 / 3, 1.0 / 3])
        let left = shares(try XCTUnwrap(tree.pruned(to: ["B", "C", "D"])))
        XCTAssertEqual(left[0], 0.5, accuracy: accuracy)
        XCTAssertEqual(left[1], 0.5, accuracy: accuracy)
    }

    /// Sizes made while a pane of a nested row is not live show the same once carried back and pruned again.
    func testGraftingCarriesSharesBackPastANarrowedColumn() throws {
        let column = SplitTree.node(axis: .vertical, children: [row("GONE", "B"), .leaf("C")], shares: [0.5, 0.5])
        let stored = SplitTree.node(axis: .horizontal, children: [column, .leaf("D")], shares: [2.0 / 3, 1.0 / 3])
        let live: Set<String> = ["B", "C", "D"]
        let shown = try XCTUnwrap(stored.pruned(to: live)).resizing(at: [], divider: 0, by: 60, length: 966, gap: 6)
        let grafted = stored.grafting(shown, keeping: live)
        XCTAssertEqual(shares(grafted).reduce(0, +), 1, accuracy: accuracy)
        XCTAssertEqual(try XCTUnwrap(grafted.pruned(to: live)).shareList(accuracy), shown.shareList(accuracy))
    }

    func testEveningARowCountsTheColumnsOfNestedRows() {
        let column = SplitTree.node(axis: .vertical, children: [row("B", "C"), .leaf("D")], shares: [0.5, 0.5])
        let tree = SplitTree.node(axis: .horizontal, children: [.leaf("A"), column], shares: [0.8, 0.2])
        XCTAssertEqual(shares(tree.evening(at: []))[0], 1.0 / 3, accuracy: accuracy)
        XCTAssertEqual(shares(tree.evening(at: [1])), [0.8, 0.2])
    }

    func testAPaneAddedToAColumnTakesHalfOfTheOneItWasDroppedOn() {
        let column = SplitTree.node(axis: .vertical, children: [.leaf("A"), .leaf("B")], shares: [0.7, 0.3])
        XCTAssertEqual(column.inserting("C", onto: "A", edge: .bottom),
                       .node(axis: .vertical, children: [.leaf("A"), .leaf("C"), .leaf("B")], shares: [0.35, 0.35, 0.3]))
    }

    func testAppendingPutsAPaneAtTheRightEndOfTheWholeRow() {
        XCTAssertEqual(SplitTree.leaf("A").appending("B"), row("A", "B"))
        let three = row("A", "B").appending("C")
        XCTAssertEqual(three.leaves, ["A", "B", "C"])
        for share in shares(three) { XCTAssertEqual(share, 1 / 3, accuracy: accuracy) }
        let stacked = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.5, 0.5])
        let beside = stacked.appending("D")
        guard case .node(.horizontal, let children, let sizes) = beside else { return XCTFail("\(beside)") }
        XCTAssertEqual(children, [stacked, .leaf("D")])
        XCTAssertEqual(sizes[0], 2 / 3, accuracy: accuracy, "a column two panes wide keeps two thirds")
        XCTAssertEqual(sizes[1], 1 / 3, accuracy: accuracy)
    }

    func testAParentSplittingTheOtherWayGetsANewNodeInTheTargetsPlace() {
        let tree = row("A", "B", shares: [0.7, 0.3]).inserting("C", onto: "B", edge: .top)
        XCTAssertEqual(tree, .node(axis: .horizontal, children: [
            .leaf("A"), .node(axis: .vertical, children: [.leaf("C"), .leaf("B")], shares: [0.5, 0.5]),
        ], shares: [0.7, 0.3]))
    }

    // MARK: - Pruning

    func testPruningANodeToOneChildCollapsesIt() {
        let tree = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.6, 0.4])
        XCTAssertEqual(tree.pruned(to: ["A", "B"]),
                       .node(axis: .vertical, children: [.leaf("A"), .leaf("B")], shares: [0.6, 0.4]))
        XCTAssertEqual(tree.pruned(to: ["B", "C"]), row("B", "C"))
        XCTAssertEqual(tree.pruned(to: ["C"]), .leaf("C"))
        XCTAssertNil(tree.pruned(to: []))
        XCTAssertEqual(tree.pruned(to: ["A", "B", "C", "Z"]), tree, "pruning to every leaf changes nothing")
    }

    /// The siblings left share the space the pane took, in the proportions they had.
    func testPruningRenormalizesTheSiblingsShares() throws {
        let pruned = try XCTUnwrap(row("A", "B", "C", shares: [0.5, 0.3, 0.2]).pruned(to: ["A", "C"]))
        XCTAssertEqual(shares(pruned)[0], 0.5 / 0.7, accuracy: accuracy)
        XCTAssertEqual(shares(pruned)[1], 0.2 / 0.7, accuracy: accuracy)
    }

    /// A node that collapses into a parent splitting the same way joins it, keeping every pane's size.
    func testACollapsedNodeThatSplitsLikeItsParentJoinsIt() throws {
        let inner = SplitTree.node(axis: .vertical, children: [.leaf("B"), row("C", "D", shares: [0.25, 0.75])],
                                   shares: [0.5, 0.5])
        let tree = SplitTree.node(axis: .horizontal, children: [.leaf("A"), inner], shares: [0.6, 0.4])
        let pruned = try XCTUnwrap(tree.pruned(to: ["A", "C", "D"]))
        guard case .node(.horizontal, let children, let shares) = pruned else { return XCTFail("\(pruned)") }
        XCTAssertEqual(children, [.leaf("A"), .leaf("C"), .leaf("D")])
        XCTAssertEqual(shares[0], 0.6, accuracy: accuracy)
        XCTAssertEqual(shares[1], 0.1, accuracy: accuracy)
        XCTAssertEqual(shares[2], 0.3, accuracy: accuracy)
    }

    // MARK: - Resizing

    func testADividerMovesOnlyItsTwoNeighbours() {
        let tree = row("A", "B", "C")
        let resized = tree.resizing(at: [], divider: 0, by: 90, length: 912, gap: 6)
        // 912 pt less two 6 pt gaps leaves 900 pt, 300 each.
        XCTAssertEqual(shares(resized)[0] * 900, 390, accuracy: accuracy)
        XCTAssertEqual(shares(resized)[1] * 900, 210, accuracy: accuracy)
        XCTAssertEqual(shares(resized)[2], shares(tree)[2])
    }

    func testADividerInANestedNodeIsAddressedByItsPath() {
        let tree = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.5, 0.5])
        let resized = tree.resizing(at: [1], divider: 0, by: -60, length: 606, gap: 6)
        XCTAssertEqual(shares(resized), [0.5, 0.5], "the outer node keeps its shares")
        guard case .node(_, let children, _) = resized else { return XCTFail() }
        XCTAssertEqual(shares(children[1])[0] * 600, 240, accuracy: accuracy)
        XCTAssertEqual(shares(children[1])[1] * 600, 360, accuracy: accuracy)
    }

    func testADividerStopsAtTheMinimumWidthAndHeight() {
        let left = row("A", "B").resizing(at: [], divider: 0, by: -500, length: 606, gap: 6)
        XCTAssertEqual(shares(left)[0] * 600, SplitTree.minPaneWidth, accuracy: accuracy)
        let right = row("A", "B").resizing(at: [], divider: 0, by: 500, length: 606, gap: 6)
        XCTAssertEqual(shares(right)[1] * 600, SplitTree.minPaneWidth, accuracy: accuracy)
        let column = SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom)
        let down = column.resizing(at: [], divider: 0, by: 1000, length: 606, gap: 6)
        XCTAssertEqual(shares(down)[1] * 600, SplitTree.minPaneHeight, accuracy: accuracy)
    }

    /// A child that splits along the divider's axis needs room for each of its panes and its gaps.
    func testANestedChildNeedsRoomForAllItsPanes() {
        let column = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.5, 0.5])
        let tree = SplitTree.node(axis: .horizontal, children: [.leaf("D"), column], shares: [0.5, 0.5])
        let resized = tree.resizing(at: [], divider: 0, by: 1000, length: 1006, gap: 6)
        XCTAssertEqual(shares(resized)[1] * 1000, 2 * SplitTree.minPaneWidth + 6, accuracy: accuracy)
        XCTAssertEqual(tree.minimumLength(along: .horizontal, gap: 6), 3 * SplitTree.minPaneWidth + 12)
        XCTAssertEqual(tree.minimumLength(along: .vertical, gap: 6), 2 * SplitTree.minPaneHeight + 6)
    }

    func testNothingMovesWhenTheNeighboursCannotBothFit() {
        let tree = row("A", "B")
        XCTAssertEqual(tree.resizing(at: [], divider: 0, by: 40, length: 2 * SplitTree.minPaneWidth + 5, gap: 6), tree)
    }

    func testEveningANodeLeavesTheRest() {
        let tree = SplitTree.node(axis: .vertical, children: [.leaf("A"), row("B", "C", shares: [0.2, 0.8])],
                                  shares: [0.7, 0.3])
        XCTAssertEqual(tree.evening(at: [1]),
                       .node(axis: .vertical, children: [.leaf("A"), row("B", "C")], shares: [0.7, 0.3]))
        XCTAssertEqual(tree.evening(at: []),
                       .node(axis: .vertical, children: [.leaf("A"), row("B", "C", shares: [0.2, 0.8])], shares: [0.5, 0.5]))
    }

    func testPaneSpaceIsTheLengthLessTheGaps() {
        XCTAssertEqual(SplitTree.paneSpace(906, count: 3, gap: 6), 894)
        XCTAssertEqual(SplitTree.paneSpace(300, count: 1, gap: 6), 300)
        XCTAssertEqual(SplitTree.paneSpace(4, count: 3, gap: 6), 0, "never negative")
    }

    // MARK: - Shape, and sizes made on a pruned tree

    func testTheShapeIgnoresShares() {
        XCTAssertTrue(row("A", "B").hasSameShape(as: row("A", "B", shares: [0.3, 0.7])))
        XCTAssertFalse(row("A", "B").hasSameShape(as: row("B", "A")))
        XCTAssertFalse(row("A", "B").hasSameShape(as: SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom)))
        XCTAssertFalse(row("A", "B").hasSameShape(as: row("A", "B", "C")))
    }

    func testGraftingWithEveryLeafKeptTakesTheShownShares() {
        let shown = row("A", "B", shares: [0.3, 0.7])
        XCTAssertEqual(row("A", "B").grafting(shown, keeping: ["A", "B"]), shown)
    }

    /// Sizes made while a member is not live go back into the stored tree; the member that isn't shown
    /// keeps its place and its share.
    func testGraftingCarriesSharesBackPastAMemberThatIsNotShown() throws {
        let stored = row("A", "GONE", "B", shares: [0.4, 0.2, 0.4])
        let shown = try XCTUnwrap(stored.pruned(to: ["A", "B"])).resizing(at: [], divider: 0, by: 60, length: 606, gap: 6)
        let grafted = stored.grafting(shown, keeping: ["A", "B"])
        XCTAssertEqual(grafted.leaves, ["A", "GONE", "B"])
        XCTAssertEqual(shares(grafted)[1], 0.2, accuracy: accuracy)
        XCTAssertEqual(shares(grafted)[0] / shares(grafted)[2], shares(shown)[0] / shares(shown)[1], accuracy: accuracy)
        XCTAssertEqual(try XCTUnwrap(grafted.pruned(to: ["A", "B"])).shareList(accuracy), shown.shareList(accuracy))
    }

    /// The shown tree flattened a node whose other pane is not live into its parent: the shares go back
    /// into both levels.
    func testGraftingThroughACollapsedNode() throws {
        let inner = SplitTree.node(axis: .vertical, children: [.leaf("GONE"), row("C", "D")], shares: [0.5, 0.5])
        let stored = SplitTree.node(axis: .horizontal, children: [.leaf("A"), inner], shares: [0.5, 0.5])
        let live: Set<String> = ["A", "C", "D"]
        let shown = try XCTUnwrap(stored.pruned(to: live)).resizing(at: [], divider: 1, by: 50, length: 912, gap: 6)
        let grafted = stored.grafting(shown, keeping: live)
        XCTAssertEqual(grafted.leaves, stored.leaves)
        XCTAssertEqual(try XCTUnwrap(grafted.pruned(to: live)).shareList(accuracy), shown.shareList(accuracy))
    }

    // MARK: - Stored trees

    func testATreeRoundTrips() throws {
        let tree = SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom).inserting("C", onto: "B", edge: .right)
            .resizing(at: [], divider: 0, by: 40, length: 606, gap: 6)
        XCTAssertEqual(try JSONDecoder().decode(SplitTree.self, from: JSONEncoder().encode(tree)), tree)
    }

    func testStoredTreesThatDescribeNoLayoutAreRefused() {
        let bad = [
            #"{"axis":"horizontal","children":[{"leaf":"A"}],"shares":[1]}"#,                      // one child
            #"{"axis":"horizontal","children":[{"leaf":"A"},{"leaf":"B"}],"shares":[1]}"#,         // a share short
            #"{"axis":"horizontal","children":[{"leaf":"A"},{"leaf":"B"}],"shares":[0.6,0.6]}"#,   // adding up to 1.2
            #"{"axis":"horizontal","children":[{"leaf":"A"},{"leaf":"B"}],"shares":[0,1]}"#,       // a share of nothing
            #"{"axis":"diagonal","children":[{"leaf":"A"},{"leaf":"B"}],"shares":[0.5,0.5]}"#,     // no such axis
            #"{"leaf":""}"#,                                                                          // no terminal
            // a child splitting the way its parent does, which this build never writes
            #"{"axis":"horizontal","children":[{"leaf":"A"},{"axis":"horizontal","children":[{"leaf":"B"},{"leaf":"C"}],"shares":[0.5,0.5]}],"shares":[0.5,0.5]}"#,
        ]
        for json in bad {
            XCTAssertThrowsError(try JSONDecoder().decode(SplitTree.self, from: Data(json.utf8)), json)
        }
    }
}

private extension SplitTree {
    /// Every node's shares depth-first, rounded to `accuracy`, so two trees compare by their sizes.
    func shareList(_ accuracy: Double) -> [Double] {
        guard case .node(_, let children, let shares) = self else { return [] }
        return shares.map { ($0 / accuracy).rounded() * accuracy } + children.flatMap { $0.shareList(accuracy) }
    }
}
