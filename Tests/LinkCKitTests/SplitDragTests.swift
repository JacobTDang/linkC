import XCTest
@testable import LinkCKit

final class SplitDragTests: XCTestCase {
    private let pair = SplitTree.leaf("A").inserting("B", onto: "A", edge: .right)

    /// The root divider moved `distance` points in a 606 pt node.
    private func widen(_ tree: SplitTree, by distance: Double) -> SplitTree {
        tree.resizing(at: [], divider: 0, by: distance, length: 606, gap: 6)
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
        let stale = SplitDrag.step(nil, over: pair.inserting("C", onto: "B", edge: .right)) { widen($0, by: 40) }
        let drag = SplitDrag.step(stale, over: pair) { widen($0, by: 30) }
        XCTAssertEqual(drag.start, pair)
        XCTAssertEqual(drag.current, widen(pair, by: 30))
    }

    func testADragShowsOnlyOverATreeOfItsShape() {
        let drag = SplitDrag.step(nil, over: pair) { widen($0, by: 30) }
        XCTAssertEqual(drag.tree(over: pair), drag.current)
        XCTAssertNil(drag.tree(over: pair.inserting("C", onto: "B", edge: .bottom)))
    }
}
