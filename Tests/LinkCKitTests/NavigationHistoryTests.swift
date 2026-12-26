import XCTest
@testable import LinkCKit

final class NavigationHistoryTests: XCTestCase {
    func testHistorySkipsABoardThatIsNoLongerShown() {
        let project = "/p"
        var history = NavigationHistory<NavigationDestination>()
        history.visit(.session("one"))
        history.visit(.board(project: project))
        history.visit(.session("two"))

        let previous = history.back { destination in
            destination.isBoardAvailable { $0 != project }
        }

        XCTAssertEqual(previous, .session("one"))
    }

    /// Each pane of a split is a place: back and forward go from one to the next, past one that is gone.
    func testThePanesOfASplitArePlacesOfTheirOwn() {
        var history = NavigationHistory<NavigationDestination>()
        for pane in ["A", "B", "C"] { history.visit(.split(project: "/p", pane: pane)) }
        XCTAssertEqual(history.back { $0 != .split(project: "/p", pane: "B") }, .split(project: "/p", pane: "A"))
        XCTAssertEqual(history.forward { _ in true }, .split(project: "/p", pane: "B"))
    }

    func testBackAndForwardMoveWithoutRecordingAnotherVisit() {
        var history = NavigationHistory<String>()
        history.visit("one")
        history.visit("two")
        history.visit("three")

        XCTAssertEqual(history.back(where: { _ in true }), "two")
        XCTAssertEqual(history.back(where: { _ in true }), "one")
        XCTAssertNil(history.back(where: { _ in true }))
        XCTAssertEqual(history.forward(where: { _ in true }), "two")
        XCTAssertEqual(history.forward(where: { _ in true }), "three")
        XCTAssertNil(history.forward(where: { _ in true }))
    }

    func testAVisitAfterGoingBackDropsForwardHistory() {
        var history = NavigationHistory<String>()
        ["one", "two", "three"].forEach { history.visit($0) }

        XCTAssertEqual(history.back(where: { _ in true }), "two")
        history.visit("four")

        XCTAssertNil(history.forward(where: { _ in true }))
        XCTAssertEqual(history.back(where: { _ in true }), "two")
    }

    func testConsecutiveDuplicateVisitsAreIgnored() {
        var history = NavigationHistory<String>()
        history.visit("one")
        history.visit("one")
        history.visit("two")

        XCTAssertEqual(history.back(where: { _ in true }), "one")
        XCTAssertNil(history.back(where: { _ in true }))
    }

    func testBackAndForwardSkipDeadEntries() {
        var history = NavigationHistory<String>()
        ["one", "dead-back", "three", "dead-forward", "five"].forEach { history.visit($0) }

        XCTAssertEqual(history.back(where: { !$0.hasPrefix("dead") }), "three")
        XCTAssertEqual(history.back(where: { !$0.hasPrefix("dead") }), "one")
        XCTAssertEqual(history.forward(where: { !$0.hasPrefix("dead") }), "three")
        XCTAssertEqual(history.forward(where: { !$0.hasPrefix("dead") }), "five")
    }

    func testHistoryKeepsAtMostFiftyEntries() {
        var history = NavigationHistory<Int>()
        (0...50).forEach { history.visit($0) }

        for expected in stride(from: 49, through: 1, by: -1) {
            XCTAssertEqual(history.back(where: { _ in true }), expected)
        }
        XCTAssertNil(history.back(where: { _ in true }), "the oldest visit was evicted")
    }
}
