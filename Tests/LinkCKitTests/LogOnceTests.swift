import XCTest
import os
@testable import LinkCKit

/// A builder that runs on a timer must say a bad value once, not on every tick.
final class LogOnceTests: XCTestCase {
    func testAMessageIsSaidOnceNoMatterHowOftenItComes() {
        let said = OSAllocatedUnfairLock<[String]>(initialState: [])
        let once = LogOnce { line in said.withLock { $0.append(line) } }
        for _ in 0..<5 { once.say("context fill nan for s1") }
        XCTAssertEqual(said.withLock { $0 }, ["context fill nan for s1"])
    }

    func testADifferentMessageIsSaidToo() {
        let said = OSAllocatedUnfairLock<[String]>(initialState: [])
        let once = LogOnce { line in said.withLock { $0.append(line) } }
        once.say("a")
        once.say("b")
        once.say("a")
        XCTAssertEqual(said.withLock { $0 }, ["a", "b"])
    }
}
