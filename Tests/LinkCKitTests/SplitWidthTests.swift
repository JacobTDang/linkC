import XCTest
@testable import LinkCKit

/// The widths a user gives the panes of a split: a divider sizes the pane on its left and no other, the row gets
/// longer or shorter by it, and the widths stay as panes come and go.
final class SplitWidthTests: XCTestCase {
    private let gap = 6.0
    private let accuracy = 1e-6

    private func row(_ children: SplitTree..., shares: [Double]? = nil) -> SplitTree {
        .node(axis: .horizontal, children: children, shares: shares ?? SplitTree.evenShares(children.count))
    }

    private func column(_ children: SplitTree...) -> SplitTree {
        .node(axis: .vertical, children: children, shares: SplitTree.evenShares(children.count))
    }

    private func layout(_ tree: SplitTree, width: Double? = nil, viewport: Double = 1000) -> SplitRowLayout {
        SplitRowLayout(tree: tree, columnWidth: width, gap: gap, viewport: viewport, margin: 12)
    }

    private func layout(_ sized: SizedSplit, viewport: Double = 1000) -> SplitRowLayout {
        layout(sized.tree, width: sized.columnWidth, viewport: viewport)
    }

    private func width(_ pane: String, in row: SplitRowLayout) -> Double {
        row.span(of: pane).map { $0.upperBound - $0.lowerBound } ?? .nan
    }

    // MARK: - Dragging a divider

    func testWideningAPaneLeavesEveryOtherAsWideAsItWas() {
        let before = layout(row(.leaf("A"), .leaf("B"), .leaf("C")))
        let after = layout(before.widening([0], by: 100))
        XCTAssertEqual(width("A", in: after), 580, accuracy: accuracy)
        XCTAssertEqual(width("B", in: after), 480, accuracy: accuracy)
        XCTAssertEqual(width("C", in: after), 480, accuracy: accuracy)
        XCTAssertEqual(after.length, before.length + 100, accuracy: accuracy)
    }

    func testNarrowingAPaneLeavesEveryOtherAsWideAsItWas() {
        let after = layout(layout(row(.leaf("A"), .leaf("B"), .leaf("C"))).widening([1], by: -200))
        XCTAssertEqual(["A", "B", "C"].map { width($0, in: after).rounded() }, [480, 280, 480])
    }

    func testTheLastPaneGetsWiderToo() {
        let after = layout(layout(row(.leaf("A"), .leaf("B"), .leaf("C"))).widening([2], by: 300))
        XCTAssertEqual(["A", "B", "C"].map { width($0, in: after).rounded() }, [480, 480, 780])
    }

    /// Two panes that fit their window: one made wider has the row scroll, one made narrower leaves room at the end.
    func testARowThatFitItsWindowGetsLongerOrShorterThanIt() {
        let fits = layout(row(.leaf("A"), .leaf("B")))
        XCTAssertFalse(fits.scrolls)
        let wider = layout(fits.widening([0], by: 100))
        XCTAssertTrue(wider.scrolls)
        XCTAssertEqual(width("B", in: wider), 497, accuracy: accuracy)
        let narrower = layout(fits.widening([0], by: -100))
        XCTAssertEqual(narrower.length, 900, accuracy: accuracy)
        XCTAssertEqual(width("B", in: narrower), 497, accuracy: accuracy)
        XCTAssertEqual(narrower.clamped(50), 0)
    }

    func testAPaneStopsAtItsNarrowest() {
        let after = layout(layout(row(.leaf("A"), .leaf("B"), .leaf("C"))).widening([0], by: -2000))
        XCTAssertEqual(width("A", in: after), SplitTree.minPaneWidth, accuracy: accuracy)
        XCTAssertEqual(width("B", in: after), 480, accuracy: accuracy)
    }

    func testAPaneAlreadyBelowItsNarrowestDoesNotJump() {
        let small = layout(row(.leaf("A"), .leaf("B"), shares: [0.1, 0.9]), width: 300)
        XCTAssertEqual(width("A", in: layout(small.widening([0], by: -10))), 60, accuracy: accuracy)
    }

    /// A pane of a row nested in a column widens the column, and the panes stacked with it: nothing else.
    func testAPaneInANestedRowWidensItsColumn() {
        let tree = row(.leaf("A"), column(row(.leaf("B"), .leaf("C")), .leaf("D")), .leaf("E"))
        let before = layout(tree)
        let after = layout(before.widening([1, 0, 0], by: 80))
        for (pane, more) in [("A", 0.0), ("B", 80), ("C", 0), ("D", 80), ("E", 0)] {
            XCTAssertEqual(width(pane, in: after), width(pane, in: before) + more, accuracy: accuracy, pane)
        }
    }

    /// The pane stacked under a nested row stops the row at its own narrowest, too.
    func testAStackedPaneKeepsItsNarrowestWidth() {
        let tree = column(row(.leaf("B"), .leaf("C")), .leaf("D"))
        let after = layout(layout(tree, width: 150).widening([0, 0], by: -500))
        XCTAssertEqual(width("B", in: after), SplitTree.minPaneWidth, accuracy: accuracy)
        XCTAssertEqual(width("C", in: after), 150, accuracy: accuracy)
    }

    /// The right end of the row stops at the window's edge when it is dragged close to it, so a row can be made to fit exactly.
    func testTheEndOfTheRowSnapsToTheWindow() {
        let short = layout(row(.leaf("A"), .leaf("B")), width: 450)
        XCTAssertEqual(short.length, 906)
        XCTAssertEqual(layout(short.widening([1], by: 90, snapping: true)).length, 1000, accuracy: accuracy)
        XCTAssertEqual(layout(short.widening([1], by: 90)).length, 996, accuracy: accuracy)
        XCTAssertEqual(layout(short.widening([1], by: 60, snapping: true)).length, 966, accuracy: accuracy)
    }

    /// A row as long as its window would make it anyway keeps no width of its own, so it goes on filling the window.
    func testARowAsLongAsItWouldBeStoresNoWidth() {
        let fits = layout(row(.leaf("A"), .leaf("B")))
        XCTAssertNil(fits.widening([0], by: 0).columnWidth)
        let short = layout(fits.widening([0], by: -100))
        XCTAssertNotNil(short.columnWidth)
        XCTAssertNil(short.widening([1], by: 97, snapping: true).columnWidth)
    }

    /// Stacked panes are as wide as the window, whatever width a row had.
    func testOneColumnFillsItsWindow() {
        XCTAssertEqual(layout(column(.leaf("A"), .leaf("B")), width: 300).length, 1000)
    }

    // MARK: - A pointer held at the window's edge

    func testADividerHeldAtTheEdgeOfTheWindowPullsTheRowAlong() {
        let four = layout(row(.leaf("A"), .leaf("B"), .leaf("C"), .leaf("D")))
        XCTAssertEqual(four.pull(at: 500, moved: 300), 0)
        XCTAssertEqual(four.pull(at: 1004, moved: 300), 0, "where the end of the row snaps to the window")
        XCTAssertGreaterThan(four.pull(at: 1011, moved: 300), 0, "the last points of a window as wide as the screen")
        XCTAssertLessThan(four.pull(at: -11, moved: -300), 0)
        XCTAssertGreaterThan(four.pull(at: 1040, moved: 300), four.pull(at: 1011, moved: 300), "faster the further out")
        XCTAssertEqual(four.pull(at: 1400, moved: 700), four.pull(at: 1100, moved: 400), "up to a limit")
    }

    /// The grip at the end of the row starts at the window's edge: pressing it, or dragging it inward, pulls nothing.
    func testADividerThatStartsAtTheEdgePullsOnlyOnceItIsDraggedOutward() {
        let fits = layout(row(.leaf("A"), .leaf("B")))
        XCTAssertEqual(fits.pull(at: 1003, moved: 0), 0)
        XCTAssertEqual(fits.pull(at: 995, moved: -8), 0)
        XCTAssertGreaterThan(fits.pull(at: 1009, moved: 6), 0)
    }

    // MARK: - Panes that come and go

    private let project: Set<String> = ["A", "B", "C", "D"]

    /// `split` with A, B, C at 300, 700 and 500 points.
    private func sized() -> ProjectSplit {
        ProjectSplit(layout: row(.leaf("A"), .leaf("B"), .leaf("C"), shares: [0.2, 7.0 / 15, 1.0 / 3]), focused: "A", columnWidth: 500)
    }

    private func widths(_ split: ProjectSplit) -> [String: Double] {
        guard let tree = split.layout else { return [:] }
        let row = layout(tree, width: split.columnWidth)
        return Dictionary(uniqueKeysWithValues: split.members.map { ($0, (width($0, in: row) * 1000).rounded() / 1000) })
    }

    func testAPaneTakenOutLeavesTheOthersAsWideAsTheyWere() {
        XCTAssertEqual(widths(sized()), ["A": 300, "B": 700, "C": 500])
        XCTAssertEqual(widths(sized().removing("B")), ["A": 300, "C": 500])
        XCTAssertEqual(widths(sized().pruned(keeping: ["B", "C"])), ["B": 700, "C": 500])
    }

    func testAPaneThatJoinsLeavesTheOthersAsWideAsTheyWere() throws {
        let joined = try sized().adding("D", onto: "A", edge: .right)
        XCTAssertEqual(widths(joined), ["A": 300, "D": 500, "B": 700, "C": 500])
        let opened = try ProjectSplit.opening("D", beside: nil, into: sized(), splittable: project)
        XCTAssertEqual(widths(opened), ["A": 300, "B": 700, "C": 500, "D": 500])
        let stacked = try sized().adding("D", onto: "B", edge: .bottom)
        XCTAssertEqual(widths(stacked), ["A": 300, "B": 700, "D": 700, "C": 500])
    }

    func testAPaneMovedLeavesTheOthersAsWideAsTheyWere() throws {
        let moved = widths(try sized().adding("A", onto: "C", edge: .right))
        XCTAssertEqual(moved["B"], 700)
        XCTAssertEqual(moved["C"], 500)
    }

    /// Two panes that swap places: the one that stays put is as wide as it was.
    func testSwappingTwoPanesKeepsTheWidthOfTheOneThatStays() throws {
        let two = ProjectSplit(layout: row(.leaf("A"), .leaf("B"), shares: [0.3, 0.7]), focused: "A", columnWidth: 500)
        XCTAssertEqual(widths(try two.adding("A", onto: "B", edge: .right)), ["B": 700, "A": 700])
    }

    /// With the rest of the row gone, a column that holds a row is the split, and as wide as it was.
    func testAColumnLeftByItselfKeepsItsWidth() {
        let nested = column(row(.leaf("B"), .leaf("C")), .leaf("D"))
        let split = ProjectSplit(layout: row(.leaf("A"), nested, shares: [0.7, 0.3]), focused: "A", columnWidth: 1000)
        XCTAssertEqual(split.pruned(keeping: ["B", "C", "D"]).columnWidth!, 450, accuracy: accuracy)
        XCTAssertEqual(split.pruned(keeping: ["B", "C"]).columnWidth!, 450, accuracy: accuracy)
    }

    /// A row inside a pane being narrowed keeps its proportions, so its narrowest pane stops it.
    func testANestedPaneIsNeverNarrowerThanItsLeast() {
        let nested = column(row(.leaf("B"), .leaf("C"), shares: [0.2, 0.8]), .leaf("D"))
        let after = layout(layout(nested, width: 600).widening([], by: -2000))
        XCTAssertEqual(width("B", in: after), SplitTree.minPaneWidth, accuracy: accuracy)
    }

    /// Heights changed while only one column is live leave the stored widths alone.
    func testResizingOneLiveColumnKeepsTheWidths() throws {
        let split = ProjectSplit(layout: row(column(.leaf("A"), .leaf("B")), .leaf("C"), shares: [0.4, 0.6]), focused: "A", columnWidth: 500)
        let shown = split.pruned(keeping: ["A", "B"]).layout!.resizing(at: [], divider: 0, by: 50, length: 606, gap: gap)
        XCTAssertEqual(try XCTUnwrap(split.resized(SizedSplit(tree: shown), liveIDs: ["A", "B"])).columnWidth, 500)
    }

    func testFocusingKeepsTheWidths() {
        XCTAssertEqual(sized().focusing("B").columnWidth, 500)
    }

    func testOnePaneLeftHasNoWidthOfItsOwn() {
        XCTAssertNil(sized().pruned(keeping: ["A"]).columnWidth)
    }

    func testASplitTheUserNeverSizedKeepsNoWidth() throws {
        let even = ProjectSplit(layout: row(.leaf("A"), .leaf("B")), focused: "A")
        XCTAssertNil(try even.adding("C", onto: "B", edge: .right).columnWidth)
    }

    // MARK: - Storing

    func testResizingStoresTheWidths() throws {
        let split = sized()
        let made = layout(split.layout!, width: split.columnWidth).widening([0], by: 60)
        let stored = try XCTUnwrap(split.resized(made, liveIDs: project))
        XCTAssertEqual(widths(stored), ["A": 360, "B": 700, "C": 500])
        XCTAssertEqual(try JSONDecoder().decode(ProjectSplit.self, from: JSONEncoder().encode(stored)), stored)
    }

    /// Widths made while a pane is not live show the same once stored and pruned again.
    func testResizingWhileAPaneIsNotLiveKeepsWhatIsShown() throws {
        let split = sized(), live: Set<String> = ["A", "C"]
        let shown = split.pruned(keeping: live)
        let made = layout(shown.layout!, width: shown.columnWidth).widening([1], by: 60)
        let stored = try XCTUnwrap(split.resized(made, liveIDs: live))
        XCTAssertEqual(stored.members, ["A", "B", "C"])
        XCTAssertEqual(widths(stored.pruned(keeping: live)), ["A": 300, "C": 560])
    }

    func testAStoredWidthThatIsNoWidthIsDropped() throws {
        for bad in ["-3", "0", "\"wide\""] {
            let split = try JSONDecoder().decode(ProjectSplit.self, from: Data(#"{"members":["A","B"],"columnWidth":\#(bad)}"#.utf8))
            XCTAssertNil(split.columnWidth, bad)
            XCTAssertEqual(split.members, ["A", "B"])
        }
    }
}
