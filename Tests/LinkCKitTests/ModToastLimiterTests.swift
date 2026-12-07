import XCTest
@testable import LinkCKit

/// How often one mod may put a message on screen.
final class ModToastLimiterTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testThreeInTenSecondsAreAllowedAndTheFourthIsNot() {
        var limiter = ModToastLimiter(count: 3, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(1)))
        XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(2)))
        XCTAssertFalse(limiter.allows("a", at: start.addingTimeInterval(3)))
        XCTAssertFalse(limiter.allows("a", at: start.addingTimeInterval(9.9)))
    }

    func testTheWindowSlides() {
        var limiter = ModToastLimiter(count: 3, window: 10)
        for second in [0.0, 1, 2] { XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(second))) }
        XCTAssertFalse(limiter.allows("a", at: start.addingTimeInterval(5)))
        XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(10)), "the first one is ten seconds old")
        XCTAssertFalse(limiter.allows("a", at: start.addingTimeInterval(10.5)), "the second one is not yet")
        XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(11)))
    }

    func testADroppedMessageDoesNotCountAgainstTheMod() {
        var limiter = ModToastLimiter(count: 1, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        for second in 1..<9 { XCTAssertFalse(limiter.allows("a", at: start.addingTimeInterval(Double(second)))) }
        XCTAssertTrue(limiter.allows("a", at: start.addingTimeInterval(10)), "spamming did not push the next allowed time out")
    }

    func testEachModHasItsOwnAllowance() {
        var limiter = ModToastLimiter(count: 1, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        XCTAssertTrue(limiter.allows("b", at: start))
        XCTAssertFalse(limiter.allows("a", at: start))
    }

    func testAModThatIsLoadedAgainStartsOver() {
        var limiter = ModToastLimiter(count: 1, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        XCTAssertFalse(limiter.allows("a", at: start))
        limiter.forget("a")
        XCTAssertTrue(limiter.allows("a", at: start))
    }
}
