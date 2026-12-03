import XCTest
@testable import LinkCKit

/// A meter is a whole number of character cells: filled, then track.
final class MeterTests: XCTestCase {
    func testFilledCellsRoundToTheNearestCell() {
        XCTAssertEqual(Meter.filledCells(percent: 0, cells: 8), 0)
        XCTAssertEqual(Meter.filledCells(percent: 50, cells: 8), 4)
        XCTAssertEqual(Meter.filledCells(percent: 38, cells: 8), 3)
        XCTAssertEqual(Meter.filledCells(percent: 100, cells: 8), 8)
    }

    func testAnyUseShowsAtLeastOneCellAndOnlyAFullWindowFillsTheMeter() {
        XCTAssertEqual(Meter.filledCells(percent: 1, cells: 8), 1)
        XCTAssertEqual(Meter.filledCells(percent: 99, cells: 8), 7)
    }

    func testAOneCellMeterFillsOnAnyUse() {
        XCTAssertEqual(Meter.filledCells(percent: 1, cells: 1), 1)
        XCTAssertEqual(Meter.filledCells(percent: 0, cells: 1), 0)
        XCTAssertEqual(Meter.filledCells(percent: 100, cells: 1), 1)
    }

    func testOutOfRangePercentsClamp() {
        XCTAssertEqual(Meter.filledCells(percent: 150, cells: 8), 8)
        XCTAssertEqual(Meter.filledCells(percent: -5, cells: 8), 0)
        XCTAssertEqual(Meter.filledCells(percent: 50, cells: 0), 0)
    }

    func testTheBarIsFilledBlocksThenTrack() {
        let bar = Meter.bar(percent: 38, cells: 8)
        XCTAssertEqual(bar.filled, "███")
        XCTAssertEqual(bar.track, "░░░░░")
    }
}
