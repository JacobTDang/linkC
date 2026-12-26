import XCTest
@testable import LinkCKit

final class SplitDragTests: XCTestCase {
    private let pair = SizedSplit(tree: SplitTree.leaf("A").inserting("B", onto: "A", edge: .right))

    /// The first pane `distance` points wider, in a window 606 points wide.
    private func widen(_ split: SizedSplit, by distance: Double) -> SizedSplit {
        SplitRowLayout(tree: split.tree, columnWidth: split.columnWidth, gap: 6, viewport: 606, margin: 12).widening([0], by: distance)
    }

    private func joined(_ id: String, _ edge: SplitEdge) -> SizedSplit {
        SizedSplit(tree: pair.tree.inserting(id, onto: "B", edge: edge))
    }

    func testTheFirstStepStartsFromTheShownTree() {
        let drag = SplitDrag.step(nil, over: pair) { widen($0, by: 30) }
        XCTAssertEqual(drag.start, pair)
        XCTAssertEqual(drag.current, widen(pair, by: 30))
    }

    /// Each step carries the drag's whole translation, so it applies to where the drag started, not
    /// to the last step.
    func testALaterStepAppliesToWhereTheDragStarted() {
        let first = SplitDrag.step(nil, over: pair) { widen($0, by: 30) }
        let second = SplitDrag.step(first, over: first.current) { widen($0, by: 50) }
        XCTAssertEqual(second.start, pair)
        XCTAssertEqual(second.current, widen(pair, by: 50))
    }

    /// A drag whose handle went away mid-drag never ended. A step on a tree of another shape starts
    /// over from what that tree shows, rather than resizing a layout that is gone.
    func testAStepOnATreeOfAnotherShapeStartsOver() {
        let stale = SplitDrag.step(nil, over: joined("C", .right)) { widen($0, by: 40) }
        let drag = SplitDrag.step(stale, over: pair) { widen($0, by: 30) }
        XCTAssertEqual(drag.start, pair)
        XCTAssertEqual(drag.current, widen(pair, by: 30))
    }

    func testADragShowsOnlyOverATreeOfItsShape() {
        let drag = SplitDrag.step(nil, over: pair) { widen($0, by: 30) }
        XCTAssertEqual(drag.split(over: pair), drag.current)
        XCTAssertNil(drag.split(over: joined("C", .bottom)))
    }
}
