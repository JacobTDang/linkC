import XCTest
@testable import LinkCKit

/// What a web tab's page is sent, and how long it lives once its tab is left.
@MainActor
final class ModWebPageTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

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

    // MARK: - Left tabs

    func testALeftPageComesBackOnceAndOnlyToItsOwnContent() {
        let a = UUID(), b = UUID()
        var parking = ModWebParking<String>(limit: 2, lifetime: 300)
        XCTAssertEqual(parking.park("a", as: a, at: 0), [])
        XCTAssertNil(parking.take(b), "another mod's page, or the same mod's after a reload, is not this one")
        XCTAssertEqual(parking.take(a), "a")
        XCTAssertNil(parking.take(a))
    }

    func testOnlyTheLastLeftPagesAreKept() {
        let ids = (0..<3).map { _ in UUID() }
        var parking = ModWebParking<String>(limit: 2, lifetime: 300)
        XCTAssertEqual(parking.park("0", as: ids[0], at: 0), [])
        XCTAssertEqual(parking.park("1", as: ids[1], at: 1), [])
        XCTAssertEqual(parking.park("2", as: ids[2], at: 2), ["0"], "the one left longest ago goes")
        XCTAssertNil(parking.take(ids[0]))
        XCTAssertEqual(parking.take(ids[2]), "2")
    }

    /// One tab can show in the panel and in a window at once: each has a page, and the last left is kept.
    func testASecondPageOfTheSameContentReplacesTheFirst() {
        let id = UUID()
        var parking = ModWebParking<String>(limit: 2, lifetime: 300)
        XCTAssertEqual(parking.park("first", as: id, at: 0), [])
        XCTAssertEqual(parking.park("second", as: id, at: 1), ["first"])
        XCTAssertEqual(parking.take(id), "second")
    }

    func testALeftPageIsClosedWhenItsTimeIsUp() {
        let a = UUID(), b = UUID()
        var parking = ModWebParking<String>(limit: 2, lifetime: 300)
        XCTAssertNil(parking.nextExpiry)
        _ = parking.park("a", as: a, at: 0)
        _ = parking.park("b", as: b, at: 100)
        XCTAssertEqual(parking.nextExpiry, 300)
        XCTAssertEqual(parking.expire(at: 299), [])
        XCTAssertEqual(parking.expire(at: 300), ["a"])
        XCTAssertEqual(parking.nextExpiry, 400)
        XCTAssertEqual(parking.take(b), "b", "one that comes back in time is not closed")
        XCTAssertNil(parking.nextExpiry)
    }

    func testLeftPagesCanBeClosedEarly() {
        let a = UUID(), b = UUID()
        var parking = ModWebParking<String>(limit: 2, lifetime: 300)
        _ = parking.park("a", as: a, at: 0)
        _ = parking.park("b", as: b, at: 0)
        XCTAssertEqual(parking.removeAll(), ["a", "b"])
        XCTAssertNil(parking.nextExpiry)
        XCTAssertNil(parking.take(b))
    }

    /// A page whose browser process dies is loaded again, but one that kills it every time is left dead.
    func testAPageThatKeepsDyingIsNotReloadedForEver() {
        var reloads = ModWebReloads()
        XCTAssertTrue(reloads.mayReload(at: 100))
        XCTAssertFalse(reloads.mayReload(at: 101))
        XCTAssertFalse(reloads.mayReload(at: 129))
        XCTAssertTrue(reloads.mayReload(at: 130), "it had lived for a while")
    }

    /// A page kept after its tab was left holds nothing of its mod's, so it hears the moment the mod's content ends.
    func testThePageEndsWhenItsModIsDisabledReloadedUntrustedOrFails() async throws {
        let source = """
        export function register($) {
          $.web.publish({ count: 1 })
          $.events.on("session.started", () => { throw new Error("broke") })
        }
        """
        let folder = try harness.writeMod("kept", in: harness.repoMods(harness.projectA), permissions: ["web", "events"], index: source,
                                          files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let id = ModID(scope: .repo(project: harness.projectA), name: "kept")
        func watchForTheEnd() throws -> XCTestExpectation {
            let ended = expectation(description: "the page ended")
            try XCTUnwrap(host.surfaces(.tab, project: harness.projectA).first?.web).page.onEnd = { ended.fulfill() }
            return ended
        }

        var ended = try watchForTheEnd()
        try Data("second".utf8).write(to: folder.appendingPathComponent("web/index.html"))
        await host.rescan()
        await fulfillment(of: [ended], timeout: 5)

        ended = try watchForTheEnd()
        await host.setEnabled(id, false)
        await fulfillment(of: [ended], timeout: 5)

        await host.setEnabled(id, true)
        ended = try watchForTheEnd()
        await host.deliver(ModEvent(name: .sessionStarted, project: harness.projectA, payload: .object([:])))
        await fulfillment(of: [ended], timeout: 5)

        await host.setEnabled(id, false)
        await host.setEnabled(id, true)
        ended = try watchForTheEnd()
        await host.setProjects([])
        await fulfillment(of: [ended], timeout: 5)
    }
}
