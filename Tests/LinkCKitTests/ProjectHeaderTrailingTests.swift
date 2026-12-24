import XCTest
@testable import LinkCKit

/// What a project's header says on its right.
final class ProjectHeaderTrailingTests: XCTestCase {
    func testAProjectWithNothingToSayAndNothingHiddenSaysNothing() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 0, rowCount: 0, isExpanded: true), .none)
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 0, rowCount: 0, isExpanded: false), .none)
    }

    func testAnOpenProjectHidesNothing() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 0, rowCount: 4, isExpanded: true), .none)
    }

    func testACollapsedProjectCountsTheRowsItHides() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 0, rowCount: 4, isExpanded: false), .hidden(4))
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 0, rowCount: 1, isExpanded: false), .hidden(1))
    }

    func testACollapsedProjectCountsTheRowsThatWantYouBeforeTheRowsItHides() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 2, rowCount: 5, isExpanded: false), .wantsYou(2),
                       "the coral count hides the count of hidden rows")
    }

    func testAnOpenProjectLeavesTheMarkToTheRowsThatWantYou() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 2, rowCount: 5, isExpanded: true), .none)
    }

    func testTheCoralCountStandsEvenWithNoRowsToCount() {
        XCTAssertEqual(ProjectHeaderTrailing.of(wantsYou: 1, rowCount: 0, isExpanded: false), .wantsYou(1))
    }
}
