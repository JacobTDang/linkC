import XCTest
@testable import LinkCKit

/// Which columns show at a panel width: the inspector beside the center only while the terminal keeps
/// 80 columns, an overlay otherwise, and one column at a time under 600pt.
final class ShellLayoutTests: XCTestCase {
    /// 7.5pt cells: 80 columns are 600pt.
    private let grid = TerminalGrid(fontCellWidth: 7.5, backingScale: 2, scrollerWidth: 0)

    /// The old layout: the inspector on the right, the canvas off.
    private func columns(_ width: CGFloat, collapsed: Bool = false, on: Bool = true, overlay: Bool = false) -> ShellColumns {
        ShellLayout.columns(width: width, grid: grid, leftCollapsed: collapsed, overlayOpen: overlay,
                            side: .right, inspectorOn: on, canvasOn: false, canvasWidth: 240, leftWidth: 240)
    }

    /// The new layout: the inspector in the left column, the canvas on the right.
    private func canvas(_ width: CGFloat, collapsed: Bool = false, on: Bool = true, overlay: Bool = false,
                        canvasWidth: CGFloat = 240, leftWidth: CGFloat = 240) -> ShellColumns {
        ShellLayout.columns(width: width, grid: grid, leftCollapsed: collapsed, overlayOpen: overlay,
                            side: .left, inspectorOn: true, canvasOn: on, canvasWidth: canvasWidth, leftWidth: leftWidth)
    }

    func testAWidePanelShowsAllThreeColumns() {
        // 1200 - 241 (left) = 959 center; 959 - 241 - 24 = 694pt = 92 columns.
        let wide = columns(1200)
        XCTAssertFalse(wide.stacked)
        XCTAssertTrue(wide.showsLeft)
        XCTAssertEqual(wide.right, .beside)
        XCTAssertTrue(wide.rightFits)
        XCTAssertEqual(wide.toggle, .flipPreference)
    }

    func testTheInspectorNeverLeavesTheTerminalUnderEightyColumns() {
        // 1000 - 241 = 759; 759 - 265 = 494pt = 65 columns.
        let tight = columns(1000)
        XCTAssertEqual(tight.right, .hidden)
        XCTAssertFalse(tight.rightFits)
        XCTAssertEqual(tight.toggle, .flipOverlay)
        XCTAssertEqual(columns(1000, overlay: true).right, .overlay)
    }

    func testTheBoundaryIsExactlyEightyColumns() {
        // center needs 600 + 265 = 865; with the left column, width 1106.
        XCTAssertEqual(columns(1106).right, .beside)
        XCTAssertEqual(columns(1105).right, .hidden)
    }

    func testCollapsingTheLeftColumnGivesItsRoomToTheCenter() {
        let collapsed = columns(1000, collapsed: true)
        XCTAssertFalse(collapsed.showsLeft)
        XCTAssertEqual(collapsed.right, .beside)
    }

    func testTheInspectorTurnedOffStaysHiddenWhereItWouldFit() {
        let off = columns(1200, on: false, overlay: true)
        XCTAssertEqual(off.right, .hidden, "where it fits, the toggle flips the preference, not an overlay")
        XCTAssertEqual(off.toggle, .flipPreference)
    }

    func testANarrowPanelStacksAndOnlyOverlays() {
        let narrow = columns(599)
        XCTAssertTrue(narrow.stacked)
        XCTAssertFalse(narrow.showsLeft)
        XCTAssertEqual(narrow.right, .hidden)
        XCTAssertEqual(narrow.toggle, .flipOverlay)
        XCTAssertEqual(columns(599, overlay: true).right, .overlay)
        XCTAssertFalse(columns(600).stacked)
    }

    func testFitsBesideMeasuresTheCenterAlone() {
        XCTAssertTrue(ShellLayout.inspectorFitsBeside(centerWidth: 865, grid: grid))
        XCTAssertFalse(ShellLayout.inspectorFitsBeside(centerWidth: 864, grid: grid))
    }

    func testAGridWithNoFontOrScreenHasNoColumns() {
        // No font measured yet, or no screen to scale by: the grid has no cell, so no columns, however wide.
        let noFont = TerminalGrid(fontCellWidth: 0, backingScale: 2, scrollerWidth: 0)
        let noScreen = TerminalGrid(fontCellWidth: 7.5, backingScale: 0, scrollerWidth: 0)
        XCTAssertEqual(noFont.cellWidth, 0)
        XCTAssertEqual(noScreen.cellWidth, 0)
        XCTAssertEqual(noFont.columns(inViewWidth: 2000), 0)
        XCTAssertEqual(noScreen.columns(inViewWidth: 2000), 0)
    }

    func testAGridWithNoCellNeverClaimsTheInspectorFits() {
        let noFont = TerminalGrid(fontCellWidth: 0, backingScale: 2, scrollerWidth: 0)
        XCTAssertFalse(ShellLayout.inspectorFitsBeside(centerWidth: 5000, grid: noFont))
        let wide = ShellLayout.columns(width: 5000, grid: noFont, leftCollapsed: false, overlayOpen: false,
                                       side: .right, inspectorOn: true, canvasOn: false, canvasWidth: 240, leftWidth: 240)
        XCTAssertFalse(wide.rightFits)
        XCTAssertEqual(wide.right, .hidden)
        XCTAssertEqual(wide.toggle, .flipOverlay)
    }

    // MARK: - The inspector on the left, the canvas on the right

    func testTheRightSideKeepsTheOldLayout() {
        let wide = columns(1200)
        XCTAssertEqual(wide.rightContent, .inspector)
        XCTAssertEqual(wide.rightWidth, ShellLayout.inspectorWidth)
        XCTAssertFalse(wide.leftHoldsInspector)
    }

    func testTheLeftSideStacksTheInspectorUnderTheTreeAndDrawsTheCanvasOnTheRight() {
        let wide = canvas(1200)
        XCTAssertTrue(wide.leftHoldsInspector)
        XCTAssertEqual(wide.rightContent, .canvas)
        XCTAssertEqual(wide.right, .beside)
        XCTAssertEqual(wide.rightWidth, 240)
    }

    func testTheCanvasTurnedOffLeavesTheInspectorOnTheLeft() {
        let off = canvas(1200, on: false)
        XCTAssertTrue(off.leftHoldsInspector)
        XCTAssertEqual(off.right, .hidden)
        XCTAssertEqual(off.toggle, .flipPreference)
    }

    func testAWideCanvasNarrowsToKeepEightyColumnsInsteadOfCoveringThem() {
        // 1200 - 241 = 959 center; 600 for 80 columns, 24 of padding and the divider leave 334.
        XCTAssertEqual(canvas(1200, canvasWidth: 300).rightWidth, 300)
        let wide = canvas(1200, canvasWidth: 591)
        XCTAssertEqual(wide.right, .beside)
        XCTAssertEqual(wide.rightWidth, 334)
        XCTAssertEqual(wide.rightRange, 160...334, "it is dragged no wider than it is drawn")
        XCTAssertTrue(wide.rightFits)
    }

    func testTheCanvasFoldsOnlyWhereItsNarrowestDoesNotFit() {
        // center needs 600 + 25 + 160 = 785; with the left column, width 1026.
        XCTAssertEqual(canvas(1026, canvasWidth: 591).right, .beside)
        XCTAssertEqual(canvas(1026, canvasWidth: 591).rightWidth, 160)
        let folded = canvas(1025, canvasWidth: 591)
        XCTAssertEqual(folded.right, .hidden)
        XCTAssertFalse(folded.rightFits)
        XCTAssertEqual(folded.toggle, .flipOverlay)
    }

    func testACanvasOverTheCenterCanStillBeResized() {
        let over = canvas(1000, overlay: true, canvasWidth: 400)
        XCTAssertEqual(over.right, .overlay)
        XCTAssertEqual(over.rightWidth, 400)
        XCTAssertEqual(over.rightRange, 160...500)
    }

    func testTheInspectorOnTheRightKeepsItsWidth() {
        XCTAssertNil(columns(1200).rightRange)
    }

    // MARK: - The left column's width

    func testTheLeftColumnTakesTheWidthTheUserGaveIt() {
        XCTAssertEqual(canvas(1600, leftWidth: 320).leftWidth, 320)
        XCTAssertEqual(canvas(1600, leftWidth: 20).leftWidth, ShellLayout.minimumLeftWidth)
        XCTAssertEqual(canvas(3000, leftWidth: 2000).leftWidth, ShellLayout.maximumLeftWidth)
    }

    func testAWideLeftColumnLeavesTheTerminalEightyColumns() {
        // 1100 - 1 - 624 = 475 with nothing on the right; the canvas's narrowest and its divider take 161 more.
        XCTAssertEqual(canvas(1100, on: false, leftWidth: 480).leftWidth, 475)
        let both = canvas(1100, leftWidth: 480)
        XCTAssertEqual(both.leftWidth, 314)
        XCTAssertEqual(both.right, .beside, "widening the left column never folds the canvas away")
        XCTAssertEqual(both.leftRange, 180...314)
    }

    func testTheLeftColumnsOwnWidthIsAlwaysAllowed() {
        // Too narrow for 80 columns beside it, as before the column could be dragged.
        let tight = canvas(700)
        XCTAssertEqual(tight.leftWidth, 240)
        XCTAssertEqual(tight.leftRange, 180...240)
    }

    func testANarrowerLeftColumnGivesItsRoomToTheCenter() {
        XCTAssertEqual(canvas(1000).right, .hidden)
        XCTAssertEqual(canvas(1000, leftWidth: 180).right, .beside)
    }

    func testTheCanvasWidthIsKeptBetweenItsFloorAndHalfThePanel() {
        XCTAssertEqual(canvas(1600, canvasWidth: 100).rightWidth, ShellLayout.minimumCanvasWidth)
        XCTAssertEqual(canvas(2400, canvasWidth: 2000).rightWidth, 1200)
        XCTAssertEqual(ShellLayout.defaultCanvasWidth, 240)
    }

    func testANarrowPanelStacksAsBeforeWhicheverSideTheInspectorIsOn() {
        let narrow = canvas(599, overlay: true)
        XCTAssertTrue(narrow.stacked)
        XCTAssertFalse(narrow.leftHoldsInspector)
        XCTAssertEqual(narrow.rightContent, .inspector)
        XCTAssertEqual(narrow.rightWidth, ShellLayout.inspectorWidth)
        XCTAssertEqual(narrow.right, .overlay)
    }

    func testCollapsingTheLeftColumnGivesTheCanvasRoom() {
        // 1000 - 241 = 759; 759 - 265 = 494pt: no room with the tree, room without it.
        XCTAssertEqual(canvas(1000).right, .hidden)
        let collapsed = canvas(1000, collapsed: true)
        XCTAssertFalse(collapsed.showsLeft)
        XCTAssertEqual(collapsed.right, .beside)
    }
}
