import XCTest
@testable import LinkCKit

final class AttentionCyclerTests: XCTestCase {
    private let ids = ["oldest", "middle", "newest"]

    func testNothingWaitingHasNoNextItem() {
        XCTAssertNil(AttentionCycler.nextID(in: [], currentSelection: nil))
    }

    func testStartsWithTheFirstItemInListedOrder() {
        XCTAssertEqual(AttentionCycler.nextID(in: ids, currentSelection: nil), "oldest")
        XCTAssertEqual(AttentionCycler.nextID(in: ids, currentSelection: "elsewhere"), "oldest")
    }

    func testAdvancesFromTheCurrentItemAndWraps() {
        XCTAssertEqual(AttentionCycler.nextID(in: ids, currentSelection: "oldest"), "middle")
        XCTAssertEqual(AttentionCycler.nextID(in: ids, currentSelection: "middle"), "newest")
        XCTAssertEqual(AttentionCycler.nextID(in: ids, currentSelection: "newest"), "oldest")
    }
}
