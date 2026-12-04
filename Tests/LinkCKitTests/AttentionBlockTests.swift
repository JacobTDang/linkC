import XCTest
@testable import LinkCKit

/// The attention block pinned at the top of the left column: whether it shows, what its header says, how many
/// rows it shows before it scrolls, and how it enters.
final class AttentionBlockTests: XCTestCase {
    private func items(_ count: Int) -> [AttentionItem] {
        (0..<count).map { index in
            AttentionItem(id: "s\(index)", title: "task-\(index)", project: "demo", status: .needsYou, trailing: nil)
        }
    }

    func testNothingNeedingYouShowsNoBlock() {
        let block = AttentionBlock(items: [])
        XCTAssertFalse(block.isShown)
        XCTAssertEqual(block.visibleRowCount, 0)
        XCTAssertFalse(block.scrolls)
    }

    func testOneItemShowsTheBlock() {
        XCTAssertTrue(AttentionBlock(items: items(1)).isShown)
    }

    func testTheQualifierIsTheItemCount() {
        XCTAssertEqual(AttentionBlock(items: items(1)).qualifier, "1")
        XCTAssertEqual(AttentionBlock(items: items(3)).qualifier, "3")
        XCTAssertEqual(AttentionBlock(items: items(12)).qualifier, "12")
    }

    func testEveryRowShowsUpToTheCap() {
        XCTAssertEqual(AttentionBlock.maxVisibleRows, 4)
        for count in 1...4 {
            let block = AttentionBlock(items: items(count))
            XCTAssertEqual(block.visibleRowCount, count)
            XCTAssertFalse(block.scrolls, "\(count) rows fit without scrolling")
        }
    }

    func testRowsPastTheCapScrollInsideTheBlock() {
        let block = AttentionBlock(items: items(5))
        XCTAssertEqual(block.visibleRowCount, 4)
        XCTAssertTrue(block.scrolls)
        XCTAssertEqual(AttentionBlock(items: items(30)).visibleRowCount, 4)
    }

    func testTheBlockEntersByASlideUnlessMotionIsReduced() {
        XCTAssertEqual(AttentionBlock.entrance(reduceMotion: false), .slide)
        XCTAssertEqual(AttentionBlock.entrance(reduceMotion: true), .fade)
    }

    func testTheSlideRunsAboutAQuarterSecond() {
        XCTAssertGreaterThanOrEqual(AttentionBlock.slideDuration, 0.25)
        XCTAssertLessThanOrEqual(AttentionBlock.slideDuration, 0.3)
    }
}
