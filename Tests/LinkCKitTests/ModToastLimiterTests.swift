import XCTest
@testable import LinkCKit

/// How often one mod may put a message on screen.
final class ModToastLimiterTests: XCTestCase {
    /// Seconds on a monotonic clock, from any starting point.
    private let start: TimeInterval = 5_000

    func testThreeInTenSecondsAreAllowedAndTheFourthIsNot() {
        var limiter = ModToastLimiter(count: 3, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        XCTAssertTrue(limiter.allows("a", at: (start + 1)))
        XCTAssertTrue(limiter.allows("a", at: (start + 2)))
        XCTAssertFalse(limiter.allows("a", at: (start + 3)))
        XCTAssertFalse(limiter.allows("a", at: (start + 9.9)))
    }

    func testTheWindowSlides() {
        var limiter = ModToastLimiter(count: 3, window: 10)
        for second in [0.0, 1, 2] { XCTAssertTrue(limiter.allows("a", at: (start + second))) }
        XCTAssertFalse(limiter.allows("a", at: (start + 5)))
        XCTAssertTrue(limiter.allows("a", at: (start + 10)), "the first one is ten seconds old")
        XCTAssertFalse(limiter.allows("a", at: (start + 10.5)), "the second one is not yet")
        XCTAssertTrue(limiter.allows("a", at: (start + 11)))
    }

    func testADroppedMessageDoesNotCountAgainstTheMod() {
        var limiter = ModToastLimiter(count: 1, window: 10)
        XCTAssertTrue(limiter.allows("a", at: start))
        for second in 1..<9 { XCTAssertFalse(limiter.allows("a", at: (start + Double(second)))) }
        XCTAssertTrue(limiter.allows("a", at: (start + 10)), "spamming did not push the next allowed time out")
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
