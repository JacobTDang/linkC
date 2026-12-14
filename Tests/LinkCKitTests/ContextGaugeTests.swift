import XCTest
@testable import LinkCKit

final class ContextGaugeTests: XCTestCase {
    func testNoReportedPercentShowsNoGauge() {
        XCTAssertNil(ContextGauge(percent: nil))
    }

    func testThePercentFillsTheBarAndLabelsIt() throws {
        let gauge = try XCTUnwrap(ContextGauge(percent: 38))
        XCTAssertEqual(gauge.fill, 0.38, accuracy: 1e-9)
        XCTAssertEqual(gauge.text, "38%")
        XCTAssertNil(gauge.tone)
    }

    func testAFullingContextTurnsAmberThenRed() {
        XCTAssertNil(ContextGauge(percent: 75)?.tone)
        XCTAssertEqual(ContextGauge(percent: 76)?.tone, .working)
        XCTAssertEqual(ContextGauge(percent: 89)?.tone, .working)
        XCTAssertEqual(ContextGauge(percent: 90)?.tone, .error)
    }

    func testAPercentOutsideTheBarIsHeldToIt() throws {
        let over = try XCTUnwrap(ContextGauge(percent: 130))
        XCTAssertEqual(over.fill, 1)
        XCTAssertEqual(over.text, "100%")
        let under = try XCTUnwrap(ContextGauge(percent: -4))
        XCTAssertEqual(under.fill, 0)
        XCTAssertEqual(under.text, "0%")
    }
}
