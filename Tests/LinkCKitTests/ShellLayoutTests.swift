import XCTest
@testable import LinkCKit

/// Which columns show at a panel width: the inspector beside the center only while the terminal keeps
/// 80 columns, an overlay otherwise, and one column at a time under 600pt.
final class ShellLayoutTests: XCTestCase {
    /// 7.5pt cells: 80 columns are 600pt.
    private let grid = TerminalGrid(fontCellWidth: 7.5, backingScale: 2, scrollerWidth: 0)

    private func columns(_ width: CGFloat, collapsed: Bool = false, on: Bool = true, overlay: Bool = false) -> ShellColumns {
        ShellLayout.columns(width: width, grid: grid, leftCollapsed: collapsed, inspectorOn: on, overlayOpen: overlay)
    }

    func testAWidePanelShowsAllThreeColumns() {
        // 1200 - 241 (left) = 959 center; 959 - 241 - 24 = 694pt = 92 columns.
        let wide = columns(1200)
        XCTAssertFalse(wide.stacked)
        XCTAssertTrue(wide.showsLeft)
        XCTAssertEqual(wide.inspector, .beside)
        XCTAssertTrue(wide.inspectorFits)
        XCTAssertEqual(wide.toggle, .flipPreference)
    }

    func testTheInspectorNeverLeavesTheTerminalUnderEightyColumns() {
        // 1000 - 241 = 759; 759 - 265 = 494pt = 65 columns.
        let tight = columns(1000)
        XCTAssertEqual(tight.inspector, .hidden)
        XCTAssertFalse(tight.inspectorFits)
        XCTAssertEqual(tight.toggle, .flipOverlay)
        XCTAssertEqual(columns(1000, overlay: true).inspector, .overlay)
    }

    func testTheBoundaryIsExactlyEightyColumns() {
        // center needs 600 + 265 = 865; with the left column, width 1106.
        XCTAssertEqual(columns(1106).inspector, .beside)
        XCTAssertEqual(columns(1105).inspector, .hidden)
    }

    func testCollapsingTheLeftColumnGivesItsRoomToTheCenter() {
        let collapsed = columns(1000, collapsed: true)
        XCTAssertFalse(collapsed.showsLeft)
        XCTAssertEqual(collapsed.inspector, .beside)
    }

    func testTheInspectorTurnedOffStaysHiddenWhereItWouldFit() {
        let off = columns(1200, on: false, overlay: true)
        XCTAssertEqual(off.inspector, .hidden, "where it fits, the toggle flips the preference, not an overlay")
        XCTAssertEqual(off.toggle, .flipPreference)
    }

    func testANarrowPanelStacksAndOnlyOverlays() {
        let narrow = columns(599)
        XCTAssertTrue(narrow.stacked)
        XCTAssertFalse(narrow.showsLeft)
        XCTAssertEqual(narrow.inspector, .hidden)
        XCTAssertEqual(narrow.toggle, .flipOverlay)
        XCTAssertEqual(columns(599, overlay: true).inspector, .overlay)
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
        let wide = ShellLayout.columns(width: 5000, grid: noFont, leftCollapsed: false, inspectorOn: true,
                                       overlayOpen: false)
        XCTAssertFalse(wide.inspectorFits)
        XCTAssertEqual(wide.inspector, .hidden)
        XCTAssertEqual(wide.toggle, .flipOverlay)
    }
}
