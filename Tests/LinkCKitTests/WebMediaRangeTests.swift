import XCTest
@testable import LinkCKit

final class WebMediaRangeTests: XCTestCase {
    func testNoRangeReturnsFullFile() {
        XCTAssertEqual(WebMediaRange.parse(header: nil, size: 100), .full)
    }

    func testSingleRangesAreInclusiveAndClamped() {
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=10-19", size: 100), .partial(start: 10, end: 19))
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=90-", size: 100), .partial(start: 90, end: 99))
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=90-200", size: 100), .partial(start: 90, end: 99))
    }

    func testSuffixRanges() {
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=-10", size: 100), .partial(start: 90, end: 99))
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=-200", size: 100), .partial(start: 0, end: 99))
    }

    func testInvalidAndUnsatisfiableRangesAreRejected() {
        for header in ["bytes=100-", "bytes=4-3", "bytes=-0", "bytes=abc-def", "bytes=+1-2", "bytes=0-1,3-4", "items=0-1", "bytes=999999999999999999999-"] {
            XCTAssertEqual(WebMediaRange.parse(header: header, size: 100), .unsatisfiable, header)
        }
        XCTAssertEqual(WebMediaRange.parse(header: "bytes=0-0", size: 0), .unsatisfiable)
    }
}
