import XCTest
@testable import LinkCKit

/// What a web tab's page is sent, and how long it lives once its tab is left.
@MainActor
final class ModWebPageTests: XCTestCase {
    // MARK: - Off screen

    /// A page nobody sees is sent nothing, however much is published, and the newest value once when it shows.
    func testAPageOffScreenIsSentOnlyTheNewestValueWhenItShows() {
        let page = ModWebPage(json: "1", media: [:])
        var delivery = ModWebDelivery()
        delivery.loaded()
        XCTAssertEqual(delivery.next(of: page), "1")
        delivery.isOnScreen = false
        page.publish("2")
        XCTAssertNil(delivery.next(of: page))
        page.publish("3")
        XCTAssertNil(delivery.next(of: page))
        delivery.isOnScreen = true
        XCTAssertEqual(delivery.next(of: page), "3")
        XCTAssertNil(delivery.next(of: page))
        delivery.isOnScreen = false
        delivery.isOnScreen = true
        XCTAssertNil(delivery.next(of: page), "nothing was published while it was away")
    }

    /// A page that loads off screen still gets its first value, so it does not show empty when it comes up.
    func testAPageThatLoadsOffScreenIsSentItsFirstValue() {
        let page = ModWebPage(json: "1", media: [:])
        var delivery = ModWebDelivery()
        delivery.isOnScreen = false
        delivery.loaded()
        XCTAssertEqual(delivery.next(of: page), "1")
        page.publish("2")
        XCTAssertNil(delivery.next(of: page))
    }
}
