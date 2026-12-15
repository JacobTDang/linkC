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
                            side: .right, inspectorOn: on, canvasOn: false, canvasWidth: 240)
    }

    /// The new layout: the inspector in the left column, the canvas on the right.
    private func canvas(_ width: CGFloat, collapsed: Bool = false, on: Bool = true, overlay: Bool = false,
                        canvasWidth: CGFloat = 240) -> ShellColumns {
        ShellLayout.columns(width: width, grid: grid, leftCollapsed: collapsed, overlayOpen: overlay,
                            side: .left, inspectorOn: true, canvasOn: on, canvasWidth: canvasWidth)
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
                                       side: .right, inspectorOn: true, canvasOn: false, canvasWidth: 240)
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

    func testAWiderCanvasFoldsSoonerToKeepEightyColumns() {
        // 1200 - 241 = 959 center; a 300pt canvas leaves 959 - 301 - 24 = 634pt = 84 columns.
        XCTAssertEqual(canvas(1200, canvasWidth: 300).right, .beside)
        // 400pt leaves 534pt = 71 columns: it folds into the overlay.
        let folded = canvas(1200, canvasWidth: 400)
        XCTAssertEqual(folded.right, .hidden)
        XCTAssertFalse(folded.rightFits)
        XCTAssertEqual(folded.toggle, .flipOverlay)
        XCTAssertEqual(canvas(1200, overlay: true, canvasWidth: 400).right, .overlay)
    }

    func testTheCanvasWidthIsKeptBetweenItsFloorAndHalfThePanel() {
        XCTAssertEqual(canvas(1600, canvasWidth: 100).rightWidth, ShellLayout.minimumCanvasWidth)
        XCTAssertEqual(canvas(1600, canvasWidth: 1000).rightWidth, 800)
        XCTAssertEqual(ShellLayout.canvasWidth(500, panelWidth: 1600), 500)
        XCTAssertEqual(ShellLayout.canvasWidth(100, panelWidth: 1600), 160)
        XCTAssertEqual(ShellLayout.canvasWidth(900, panelWidth: 1600), 800)
        // A panel too narrow for both bounds keeps the floor.
        XCTAssertEqual(ShellLayout.canvasWidth(240, panelWidth: 200), 160)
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
