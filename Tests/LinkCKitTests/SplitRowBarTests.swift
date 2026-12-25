import XCTest
@testable import LinkCKit

/// What shows that a split's row goes on out of sight: the counts at its ends, and the bar of dashes under it.
final class SplitRowBarTests: XCTestCase {
    private func row(_ children: SplitTree...) -> SplitTree {
        .node(axis: .horizontal, children: children, shares: SplitTree.evenShares(children.count))
    }

    private func column(_ children: SplitTree...) -> SplitTree {
        .node(axis: .vertical, children: children, shares: SplitTree.evenShares(children.count))
    }

    /// Four panes of 480 with gaps of 6, 1938 points in all. The window shows 1000 of them, and 12 more at each side.
    private var four: SplitRowLayout {
        SplitRowLayout(tree: row(.leaf("A"), .leaf("B"), .leaf("C"), .leaf("D")), gap: 6, viewport: 1000, margin: 12)
    }

    // MARK: - The row

    func testARowScrollsOnlyWhenItIsLongerThanItsWindow() {
        XCTAssertEqual(four.length, 1938)
        XCTAssertTrue(four.scrolls)
        XCTAssertFalse(SplitRowLayout(tree: row(.leaf("A"), .leaf("B")), gap: 6, viewport: 1000, margin: 12).scrolls)
        XCTAssertFalse(SplitRowLayout(tree: .leaf("A"), gap: 6, viewport: 0, margin: 12).scrolls)
    }

    func testEachColumnIsNamedByAPaneAsWideAsItIs() {
        XCTAssertEqual(row(.leaf("A"), .leaf("B")).columnPanes, ["A", "B"])
        XCTAssertEqual(column(.leaf("A"), .leaf("B")).columnPanes, ["A"])
        XCTAssertEqual(row(.leaf("A"), column(.leaf("B"), row(.leaf("C"), .leaf("D")))).columnPanes, ["A", "C", "D"])
    }

    // MARK: - The counts at the ends

    func testPanesNotWhollyInViewAreCountedAtTheEndTheyReachPast() {
        XCTAssertEqual(four.hidden(at: 0).left, 0)
        XCTAssertEqual(four.hidden(at: 0).right, 2)
        XCTAssertEqual(four.hidden(at: 486).left, 1, "B stands at the window's edge, whole")
        XCTAssertEqual(four.hidden(at: 486).right, 1)
        XCTAssertEqual(four.hidden(at: 495).left, 1, "whole as far as the window's very edge")
        XCTAssertEqual(four.hidden(at: 600).left, 2, "B is cut off")
        XCTAssertEqual(four.hidden(at: 938).left, 2)
        XCTAssertEqual(four.hidden(at: 938).right, 0)
    }

    func testStackedPanesAreCountedEach() {
        let tree = row(column(.leaf("A"), .leaf("B")), .leaf("C"), .leaf("D"))
        XCTAssertEqual(SplitRowLayout(tree: tree, gap: 6, viewport: 1000, margin: 12).hidden(at: 452).left, 2)
    }

    /// A title gives way to the count drawn over its end, and only there.
    func testATitleMakesRoomForTheCount() {
        XCTAssertEqual(four.titleInsets(of: "B", at: 495, reach: 34).leading, 31, "three points from the window's edge")
        XCTAssertEqual(four.titleInsets(of: "B", at: 486, reach: 34).leading, 22)
        XCTAssertEqual(four.titleInsets(of: "B", at: 460, reach: 34).leading, 0)
        XCTAssertEqual(four.titleInsets(of: "C", at: 443, reach: 34).trailing, 31)
        XCTAssertEqual(four.titleInsets(of: "C", at: 452, reach: 34).trailing, 22)
        XCTAssertEqual(four.titleInsets(of: "B", at: 452, reach: 34).trailing, 0)
    }

    func testNoTitleMakesRoomWhereNothingIsHidden() {
        XCTAssertEqual(four.titleInsets(of: "A", at: 0, reach: 34).leading, 0)
        XCTAssertEqual(four.titleInsets(of: "D", at: 938, reach: 34).trailing, 0)
        XCTAssertEqual(four.titleInsets(of: "Z", at: 486, reach: 34).leading, 0, "a pane that is not here")
    }

    // MARK: - The bar

    func testOneDashForEachColumn() {
        let bar = SplitRowBar(row: four, room: 900)
        XCTAssertEqual(bar.panes, ["A", "B", "C", "D"])
        XCTAssertEqual(bar.dash, 24)
        XCTAssertEqual(bar.width, 4 * 24 + 3 * 6)
        XCTAssertEqual(bar.span(ofDash: 1), 30...54)
    }

    func testDashesGetShorterWhereThereIsLittleRoom() {
        let bar = SplitRowBar(row: four, room: 58)
        XCTAssertEqual(bar.dash, 10)
        XCTAssertEqual(bar.width, 58)
    }

    func testThePartOfADashInViewIsLit() throws {
        let bar = SplitRowBar(row: four, room: 900)
        XCTAssertEqual(bar.lit(dash: 0, at: 0), 0...24)
        XCTAssertEqual(bar.lit(dash: 1, at: 0), 30...54)
        let cut = try XCTUnwrap(bar.lit(dash: 2, at: 0))
        XCTAssertEqual(cut.lowerBound, 60)
        XCTAssertEqual(cut.upperBound, 60 + 24 * 40 / 480, accuracy: 0.001, "40 of C's 480 points show")
        XCTAssertNil(bar.lit(dash: 3, at: 0))
        XCTAssertEqual(bar.lit(dash: 0, at: 252), 12...24)
        XCTAssertNil(bar.lit(dash: 0, at: 475), "too little of A shows to draw")
    }

    func testAPlaceOnTheBarIsThePaneNearestIt() {
        let bar = SplitRowBar(row: four, room: 900)
        XCTAssertEqual(bar.pane(at: -5), "A")
        XCTAssertEqual(bar.pane(at: 26), "A")
        XCTAssertEqual(bar.pane(at: 28), "B")
        XCTAssertEqual(bar.pane(at: 500), "D")
    }

    /// The part taken hold of stays under the pointer: from one dash to the next is a pane and its gap, at one pace.
    func testADragMovesTheRowByWhatThePointerPassesOnTheBar() {
        let bar = SplitRowBar(row: four, room: 900)
        XCTAssertEqual(bar.offset(draggedFrom: 10, to: 20, startingAt: 0), 162, accuracy: 0.001)
        XCTAssertEqual(bar.offset(draggedFrom: 10, to: 30, startingAt: 0), 324, accuracy: 0.001, "over the space between dashes too")
        XCTAssertEqual(bar.offset(draggedFrom: 10, to: 40, startingAt: 0), 486, accuracy: 0.001)
        XCTAssertEqual(bar.offset(draggedFrom: 40, to: 10, startingAt: 486), 0, accuracy: 0.001)
        XCTAssertEqual(bar.offset(draggedFrom: 10, to: 900, startingAt: 0), 938, "it stops at the row's end")
    }

    func testADragBegunOutsideTheLitPartFirstBringsThatPlaceToTheMiddle() {
        let bar = SplitRowBar(row: four, room: 900)
        XCTAssertEqual(bar.offset(draggedFrom: 72, to: 72, startingAt: 0), 972 + 12 * 16.2 - 500, accuracy: 0.001)
    }

    func testAnUnevenRowStillDragsPaneForPane() {
        let tree = SplitTree.node(axis: .horizontal, children: [.leaf("A"), .leaf("B"), .leaf("C")], shares: [0.5, 0.25, 0.25])
        let bar = SplitRowBar(row: SplitRowLayout(tree: tree, gap: 6, viewport: 1000, margin: 12), room: 900)
        XCTAssertEqual(bar.offset(draggedFrom: 0, to: 15, startingAt: 0), 363, accuracy: 0.001, "half of A's 720 points and its gap")
    }
}
