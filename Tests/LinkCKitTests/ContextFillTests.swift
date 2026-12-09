import XCTest
@testable import LinkCKit

final class ContextFillTests: XCTestCase {
    func testClaudesReportedPercentWinsOverTheEstimate() {
        // 317k tokens against an assumed 200k window estimates 100%; Claude says 77% of its real window.
        XCTAssertEqual(ContextFill.resolve(reportedPercent: 77, estimated: 1), 0.77)
    }

    func testTheEstimateIsUsedWhenNothingIsReported() {
        XCTAssertEqual(ContextFill.resolve(reportedPercent: nil, estimated: 0.4), 0.4)
    }

    func testNothingKnownGivesNothing() {
        XCTAssertNil(ContextFill.resolve(reportedPercent: nil, estimated: nil))
    }

    func testAReportAloneIsEnough() {
        XCTAssertEqual(ContextFill.resolve(reportedPercent: 0, estimated: nil), 0)
        XCTAssertEqual(ContextFill.resolve(reportedPercent: 100, estimated: nil), 1)
    }
}
