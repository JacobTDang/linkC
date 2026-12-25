import AppKit
import os
import XCTest
@testable import LinkCKit

final class MotionTests: XCTestCase {
    func testEveryMoveIsShort() {
        for duration in [Motion.enter, Motion.fold, Motion.arrive] {
            XCTAssertGreaterThanOrEqual(duration, 0.1)
            XCTAssertLessThanOrEqual(duration, 0.25)
        }
        XCTAssertFalse(Motion.plays(at: Motion.arrive, last: 0), "one entrance is over before the next can play")
    }

    private func entrance(_ move: NavigationMove?, _ style: Motion.Style, reduceMotion: Bool = false) -> Motion.Entrance {
        Motion.entrance(move, style: style, reduceMotion: reduceMotion)
    }

    func testBackComesFromTheLeftAndForwardFromTheRight() {
        XCTAssertLessThan(entrance(.back, .slide).x, 0)
        XCTAssertGreaterThan(entrance(.forward, .slide).x, 0)
        XCTAssertEqual(entrance(.back, .unfold).pivot, 0, "it opens from the side it comes from")
        XCTAssertEqual(entrance(.forward, .unfold).pivot, 1)
    }

    func testEveryStyleLooksDifferent() {
        for move in [NavigationMove.back, .forward] {
            let all = Motion.Style.allCases.map { entrance(move, $0) }
            for (index, one) in all.enumerated() {
                XCTAssertFalse(all[..<index].contains(one), "\(Motion.Style.allCases[index])")
                XCTAssertNotEqual(one, .rest)
            }
        }
    }

    /// Anything drawn larger than its place would cover the pane beside it.
    func testNothingComesInLargerThanItsPlace() {
        for style in Motion.Style.allCases {
            XCTAssertLessThanOrEqual(entrance(.forward, style).scaleX, 1)
            XCTAssertLessThanOrEqual(entrance(.forward, style).scaleY, 1)
        }
    }

    func testTheFirstThingOpenedAndReduceMotionOnlyFade() {
        let fade = Motion.Entrance(opacity: entrance(.back, .slide).opacity)
        for style in Motion.Style.allCases {
            XCTAssertEqual(entrance(nil, style), fade, "nothing was open before it")
            for move in [NavigationMove.back, .forward, nil] { XCTAssertEqual(entrance(move, style, reduceMotion: true), fade) }
        }
    }

    func testWhatComesInCanBeReadFromItsFirstFrame() {
        for style in Motion.Style.allCases { XCTAssertGreaterThan(entrance(.back, style).opacity, 0) }
    }

    func testEachMoveComesInByAnotherStyleThanTheLast() {
        let offers = OSAllocatedUnfairLock(initialState: [[Motion.Style]]())
        var history = NavigationHistory<Int>(pickStyle: { styles in offers.withLock { $0.append(styles) }; return styles[0] })
        var styles: [Motion.Style] = []
        for place in 0..<8 { history.visit(place); styles.append(history.lastStyle) }
        _ = history.back { _ in true }; styles.append(history.lastStyle)
        _ = history.forward { _ in true }; styles.append(history.lastStyle)
        for (one, next) in zip(styles, styles.dropFirst()) { XCTAssertNotEqual(one, next) }
        let offered = offers.withLock { $0 }
        XCTAssertEqual(offered.count, 10, "picked once for each move")
        XCTAssertTrue(offered.dropFirst().allSatisfy { $0.count == Motion.Style.allCases.count - 1 })

        history.visit(7)
        _ = history.forward { _ in true }
        XCTAssertEqual(offers.withLock { $0.count }, 10, "no move, no pick")
    }

    func testEveryStyleTurnsUp() {
        var history = NavigationHistory<Int>()
        var seen: Set<Motion.Style> = []
        for place in 0..<500 { history.visit(place); seen.insert(history.lastStyle) }
        XCTAssertEqual(seen, Set(Motion.Style.allCases))
    }

    func testOnlyASwitchWellAfterTheLastOnePlays() {
        XCTAssertTrue(Motion.plays(at: 10, last: nil))
        XCTAssertFalse(Motion.plays(at: 10.1, last: 10), "keys pressed quickly show each terminal at once")
        XCTAssertTrue(Motion.plays(at: 11, last: 10))
    }

    func testHistoryKnowsWhichWayItLastMoved() {
        var history = NavigationHistory<String>()
        history.visit("one")
        history.visit("two")
        XCTAssertEqual(history.lastMove, .forward, "a new place is ahead of the last one")
        _ = history.back { _ in true }
        XCTAssertEqual(history.lastMove, .back)
        history.visit("one")
        XCTAssertEqual(history.lastMove, .back, "the place moved to, said again, is no new visit")
        _ = history.forward { _ in true }
        XCTAssertEqual(history.lastMove, .forward)
        history.visit("three", move: .back)
        XCTAssertEqual(history.lastMove, .back)
        _ = history.forward { _ in true }
        XCTAssertEqual(history.lastMove, .back, "there was nowhere to go")
        XCTAssertEqual(history.current, "three")
    }

    /// A click slides as the keys do: from the side the clicked tab or row is on.
    func testAPickEntersFromTheSideItIsOn() {
        let order = ["one", "two", "three"]
        XCTAssertEqual(NavigationMove.pick("three", after: "one", in: order), .forward)
        XCTAssertEqual(NavigationMove.pick("one", after: "two", in: order), .back)
        XCTAssertEqual(NavigationMove.pick("one", after: nil, in: order), .forward)
        XCTAssertEqual(NavigationMove.pick("settings", after: "three", in: order), .forward, "not in the list: something new")
    }
}

/// The terminal's entrance is drawn by its host's layer: no size, focus or main-thread work waits on it.
@MainActor
final class TerminalEntranceTests: XCTestCase {
    private var now = 100.0
    private lazy var window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [], backing: .buffered, defer: true)

    private func host() -> TerminalHostView {
        let host = TerminalHostView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        host.now = { [unowned self] in now }
        return host
    }

    private func isEntering(_ host: TerminalHostView) -> Bool { host.layer?.animation(forKey: TerminalHostView.entranceKey) != nil }

    func testANewTerminalEntersAtItsFullSizeWithTheKeyboard() {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        let view = KeyView()
        host.show(view, entrance: Motion.entrance(.back, style: .slide, reduceMotion: false))
        XCTAssertTrue(isEntering(host))
        XCTAssertEqual(view.frame, host.bounds)
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(host.layer?.opacity, 1, "it rests fully drawn, whatever becomes of the entrance")
    }

    /// Where `point` of a terminal is drawn, in its host, in the first frame of an entrance.
    private func start(_ style: Motion.Style, _ point: CGPoint) throws -> CGPoint {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.show(KeyView(), entrance: Motion.entrance(.forward, style: style, reduceMotion: false))
        let layer = try XCTUnwrap(host.layer)
        let group = try XCTUnwrap(layer.animation(forKey: TerminalHostView.entranceKey) as? CAAnimationGroup)
        let move = try XCTUnwrap(group.animations?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == "sublayerTransform" })
        let from = CATransform3DGetAffineTransform(try XCTUnwrap(move.fromValue as? NSValue).caTransform3DValue)
        // Core Animation turns what a layer holds about the layer's anchor.
        let anchor = CGPoint(x: layer.anchorPoint.x * layer.bounds.width, y: layer.anchorPoint.y * layer.bounds.height)
        let moved = CGPoint(x: point.x - anchor.x, y: point.y - anchor.y).applying(from)
        return CGPoint(x: moved.x + anchor.x, y: moved.y + anchor.y)
    }

    func testAnEntranceScalesAboutItsMiddleAndUnfoldsFromItsSide() throws {
        for style in [Motion.Style.zoom, .pop] {
            let middle = try start(style, CGPoint(x: 150, y: 100))
            XCTAssertEqual(middle.x, 150, accuracy: 0.01)
            XCTAssertEqual(middle.y, 100, accuracy: 0.01)
            XCTAssertGreaterThan(try start(style, .zero).x, 1)
        }
        XCTAssertEqual(try start(.unfold, CGPoint(x: 300, y: 0)).x, 300, accuracy: 0.01)
        XCTAssertGreaterThan(try start(.unfold, .zero).x, 1)
    }

    func testRiseComesFromBelowAndDropFromAbove() throws {
        XCTAssertLessThan(try start(.rise, .zero).y, -1, "up is more in a view that is not flipped")
        XCTAssertGreaterThan(try start(.drop, .zero).y, 1)
        XCTAssertGreaterThan(try start(.slide, .zero).x, 1)
        XCTAssertTrue(host().layer?.masksToBounds == true, "nothing beside it is drawn over")
    }

    func testTheSameTerminalAgainDoesNotEnter() {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        let view = KeyView()
        host.show(view)
        host.show(view, entrance: Motion.entrance(nil, style: .slide, reduceMotion: false))
        XCTAssertFalse(isEntering(host))
    }

    func testAQuickSecondSwitchEndsTheEntranceAndShowsItsTerminalAtOnce() {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.show(KeyView(), entrance: Motion.entrance(nil, style: .slide, reduceMotion: false))
        now += 0.05
        host.show(KeyView(), entrance: Motion.entrance(nil, style: .slide, reduceMotion: false))
        XCTAssertFalse(isEntering(host))
        now += 1
        host.show(KeyView(), entrance: Motion.entrance(nil, style: .slide, reduceMotion: false))
        XCTAssertTrue(isEntering(host))
    }

    func testAHostWithNoWindowYetEntersWhenItHasOne() {
        let host = host()
        host.show(KeyView(), entrance: Motion.entrance(nil, style: .slide, reduceMotion: false))
        XCTAssertFalse(isEntering(host))
        window.isReleasedWhenClosed = false
        window.contentView = host
        XCTAssertTrue(isEntering(host))
        XCTAssertEqual(host.layer?.animation(forKey: TerminalHostView.entranceKey)?.fillMode, .backwards,
                       "the frame before it begins must not show the terminal fully drawn")
    }
}

private final class KeyView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
