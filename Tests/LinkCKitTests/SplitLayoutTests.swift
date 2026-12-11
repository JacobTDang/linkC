import XCTest
@testable import LinkCKit

final class SplitLayoutTests: XCTestCase {
    /// The edge nearest the pointer, relative to the pane's size; y grows downward.
    func testTheNearestEdgeWins() {
        let size = CGSize(width: 400, height: 200)
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 10, y: 100), in: size), .left)
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 390, y: 100), in: size), .right)
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 200, y: 5), in: size), .top)
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 200, y: 195), in: size), .bottom)
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 100, y: 100), in: size), .left, "a quarter across is nearer the side than the middle row is to top or bottom")
        XCTAssertEqual(SplitLayout.edge(at: CGPoint(x: 100, y: 60), in: size), .left, "measured as a fraction of each side: 100/400 = 0.25 from the left beats 60/200 = 0.30 from the top; raw pixels would say top")
    }
}
