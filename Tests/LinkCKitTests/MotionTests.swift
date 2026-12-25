import AppKit
import XCTest
@testable import LinkCKit

final class MotionTests: XCTestCase {
    func testEveryMoveIsShort() {
        for duration in [Motion.enter, Motion.fold] {
            XCTAssertGreaterThanOrEqual(duration, 0.1)
            XCTAssertLessThanOrEqual(duration, 0.18)
        }
    }

    func testBackComesFromTheLeftAndForwardFromTheRight() {
        XCTAssertLessThan(Motion.entrance(.back, reduceMotion: false).offset, 0)
        XCTAssertGreaterThan(Motion.entrance(.forward, reduceMotion: false).offset, 0)
        XCTAssertEqual(Motion.entrance(nil, reduceMotion: false).offset, 0, "nothing was open before it")
    }

    func testReduceMotionKeepsTheFadeAndDropsTheSlide() {
        for move in [NavigationMove.back, .forward, nil] {
            let entrance = Motion.entrance(move, reduceMotion: true)
            XCTAssertEqual(entrance.offset, 0)
            XCTAssertEqual(entrance.opacity, Motion.entrance(move, reduceMotion: false).opacity)
        }
    }

    func testWhatComesInCanBeReadFromItsFirstFrame() {
        XCTAssertGreaterThan(Motion.entrance(.back, reduceMotion: false).opacity, 0)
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
        host.show(view, entrance: Motion.entrance(.back, reduceMotion: false))
        XCTAssertTrue(isEntering(host))
        XCTAssertEqual(view.frame, host.bounds)
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(host.layer?.opacity, 1, "it rests fully drawn, whatever becomes of the entrance")
    }

    func testTheSameTerminalAgainDoesNotEnter() {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        let view = KeyView()
        host.show(view)
        host.show(view, entrance: Motion.entrance(nil, reduceMotion: false))
        XCTAssertFalse(isEntering(host))
    }

    func testAQuickSecondSwitchEndsTheEntranceAndShowsItsTerminalAtOnce() {
        let host = host()
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.show(KeyView(), entrance: Motion.entrance(nil, reduceMotion: false))
        now += 0.05
        host.show(KeyView(), entrance: Motion.entrance(nil, reduceMotion: false))
        XCTAssertFalse(isEntering(host))
        now += 1
        host.show(KeyView(), entrance: Motion.entrance(nil, reduceMotion: false))
        XCTAssertTrue(isEntering(host))
    }

    func testAHostWithNoWindowYetEntersWhenItHasOne() {
        let host = host()
        host.show(KeyView(), entrance: Motion.entrance(nil, reduceMotion: false))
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
