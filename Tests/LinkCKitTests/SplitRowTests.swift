import XCTest
@testable import LinkCKit

/// A split wider than its window: how long its row is, where each pane stands in it, how far it scrolls to show
/// one, and which swipes move it.
final class SplitRowTests: XCTestCase {
    private let gap = 6.0

    private func row(_ children: SplitTree..., shares: [Double]? = nil) -> SplitTree {
        .node(axis: .horizontal, children: children, shares: shares ?? SplitTree.evenShares(children.count))
    }

    private func column(_ children: SplitTree...) -> SplitTree {
        .node(axis: .vertical, children: children, shares: SplitTree.evenShares(children.count))
    }

    // MARK: - Length

    func testColumnsAreThePanesSideBySide() {
        XCTAssertEqual(SplitTree.leaf("A").columns, 1)
        XCTAssertEqual(row(.leaf("A"), .leaf("B"), .leaf("C")).columns, 3)
        XCTAssertEqual(column(.leaf("A"), .leaf("B")).columns, 1, "stacked panes share a column")
        XCTAssertEqual(row(.leaf("A"), column(.leaf("B"), row(.leaf("C"), .leaf("D")))).columns, 3)
    }

    func testARowThatFitsIsAsLongAsItsWindow() {
        let two = row(.leaf("A"), .leaf("B"))
        XCTAssertEqual(two.rowLength(viewport: 1200, gap: gap), 1200)
        XCTAssertEqual(two.rowLength(viewport: 886, gap: gap), 886, "two panes at their narrowest and their gap fit exactly")
        XCTAssertEqual(column(.leaf("A"), .leaf("B")).rowLength(viewport: 300, gap: gap), 300)
    }

    func testARowThatDoesNotFitGivesEveryColumnTheReadableWidth() {
        let three = row(.leaf("A"), .leaf("B"), .leaf("C"))
        XCTAssertEqual(three.rowLength(viewport: 1200, gap: gap), 3 * SplitTree.readablePaneWidth + 2 * gap)
        XCTAssertEqual(row(.leaf("A"), .leaf("B")).rowLength(viewport: 885, gap: gap), 966)
    }

    /// A window narrower than a readable pane shows one whole pane at a time.
    func testANarrowWindowMakesEachPaneAsWideAsItself() {
        XCTAssertEqual(row(.leaf("A"), .leaf("B")).rowLength(viewport: 300, gap: gap), 606)
    }

    func testAWindowWithNoSizeYetHasNoLength() {
        XCTAssertEqual(row(.leaf("A"), .leaf("B")).rowLength(viewport: 0, gap: gap), 0)
    }

    // MARK: - Where a pane stands

    func testAPanesPlaceInTheRow() throws {
        let tree = row(.leaf("A"), .leaf("B"), .leaf("C"), shares: [0.5, 0.25, 0.25])
        XCTAssertEqual(tree.span(of: "A", length: 1012, gap: gap), 0...500)
        XCTAssertEqual(tree.span(of: "B", length: 1012, gap: gap), 506...756)
        XCTAssertEqual(tree.span(of: "C", length: 1012, gap: gap), 762...1012)
        XCTAssertNil(tree.span(of: "Z", length: 1012, gap: gap))
    }

    func testAPaneInAColumnStandsWhereItsColumnDoes() {
        let tree = row(.leaf("A"), column(.leaf("B"), row(.leaf("C"), .leaf("D"))))
        XCTAssertEqual(tree.span(of: "B", length: 1006, gap: gap), 506...1006)
        XCTAssertEqual(tree.span(of: "D", length: 1006, gap: gap), 759...1006)
    }

    // MARK: - Scrolling to a pane

    /// Four panes of 480 with gaps of 6, 1938 points in all. The window shows 1000 of them, and 12 more at each side.
    private var four: SplitRowLayout {
        SplitRowLayout(tree: row(.leaf("A"), .leaf("B"), .leaf("C"), .leaf("D")), gap: gap, viewport: 1000, margin: 12)
    }

    func testAPaneWhollyInViewScrollsNothing() {
        XCTAssertEqual(four.offset(showing: "B", from: 200), 200)
        XCTAssertEqual(four.offset(showing: "B", from: 495), 495, "at the window's very edge")
        XCTAssertEqual(four.offset(showing: "C", from: 443), 443)
    }

    /// The line beside it stands at the window's edge, so nothing of the next pane shows there.
    func testAPaneCutOffScrollsUntilItsDividerIsAtTheWindowsEdge() {
        XCTAssertEqual(four.offset(showing: "C", from: 0), 443, "the window ends at 1455, between C and D")
        XCTAssertEqual(four.offset(showing: "B", from: 700), 495, "the window starts at 483, between A and B")
    }

    func testThePanesAtTheEndsScrollToTheRowsEnds() {
        XCTAssertEqual(four.offset(showing: "A", from: 300), 0)
        XCTAssertEqual(four.offset(showing: "D", from: 0), 938)
    }

    func testAPaneWiderThanTheWindowShowsFromItsLeftEdge() {
        let layout = SplitRowLayout(tree: row(.leaf("A"), .leaf("B"), .leaf("C"), shares: [0.2, 0.6, 0.2]), gap: gap, viewport: 500, margin: 12)
        XCTAssertEqual(layout.offset(showing: "B", from: 0), 303)
        XCTAssertEqual(layout.offset(showing: "B", from: 1200), 303)
    }

    func testAPaneThatIsNotInTheRowScrollsNothing() {
        XCTAssertNil(four.offset(showing: "Z", from: 200))
    }

    func testAnOffsetStaysInTheRow() {
        XCTAssertEqual(four.clamped(-20), 0)
        XCTAssertEqual(four.clamped(1900), 938)
        XCTAssertEqual(SplitRowLayout(tree: .leaf("A"), gap: gap, viewport: 1000, margin: 12).clamped(900), 0, "a row that fits never scrolls")
    }

    func testWhetherAPaneShowsWhole() {
        XCTAssertTrue(four.shows("B", at: 0))
        XCTAssertFalse(four.shows("C", at: 0))
        XCTAssertTrue(four.shows("B", at: 498.6), "a fraction of a point is not a cut")
        XCTAssertFalse(four.shows("Z", at: 0))
    }

    // MARK: - Whose swipe it is

    private func step(_ phase: SplitSwipe.Phase, _ dx: Double, _ dy: Double) -> SplitSwipe.Step {
        SplitSwipe.Step(phase: phase, deltaX: dx, deltaY: dy)
    }

    func testASidewaysSwipeMovesTheRowMomentumIncluded() {
        var swipe = SplitSwipe()
        XCTAssertEqual(swipe.take(step(.began, -6, 1)), .row)
        XCTAssertEqual(swipe.take(step(.going, -2, 30)), .row, "the axis is settled once, however the fingers wander")
        XCTAssertEqual(swipe.take(step(.ended, 0, 0)), .row)
        XCTAssertEqual(swipe.take(step(.momentum, -9, 0)), .row)
        XCTAssertEqual(swipe.take(step(.momentum, 0, 0)), .row)
    }

    func testAnUpAndDownSwipeStaysWithThePaneMomentumIncluded() {
        var swipe = SplitSwipe()
        XCTAssertEqual(swipe.take(step(.began, 1, 8)), .pane)
        XCTAssertEqual(swipe.take(step(.going, 40, 0)), .pane)
        XCTAssertEqual(swipe.take(step(.momentum, 40, 0)), .pane)
    }

    /// The first points of a swipe say little: they wait until it is clear where it goes.
    func testAStartTooSmallToTellIsHeld() {
        var swipe = SplitSwipe()
        XCTAssertEqual(swipe.take(step(.began, 0, 0)), .held)
        XCTAssertEqual(swipe.take(step(.going, 1, 1)), .held)
        XCTAssertEqual(swipe.take(step(.going, 3, 0)), .row)
        XCTAssertEqual(swipe.take(step(.began, 0, 0)), .held, "the next swipe is judged afresh")
        XCTAssertEqual(swipe.take(step(.going, 0, -5)), .pane)
    }

    /// Fingers that rested and lifted scrolled nothing: whoever is under them hears of it.
    func testASwipeThatEndsUnsettledGoesToThePane() {
        var swipe = SplitSwipe()
        XCTAssertEqual(swipe.take(step(.began, 0, 0)), .held)
        XCTAssertEqual(swipe.take(step(.ended, 0, 0)), .pane)
    }

    func testAMouseWheelIsJudgedTurnByTurn() {
        var swipe = SplitSwipe()
        XCTAssertEqual(swipe.take(step(.wheel, 1, 0)), .row)
        XCTAssertEqual(swipe.take(step(.wheel, 0, 1)), .pane)
        XCTAssertEqual(swipe.take(step(.wheel, 0, 0)), .pane)
    }
}
