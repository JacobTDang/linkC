import AppKit
import XCTest
@testable import LinkCKit

/// Showing a terminal must not disturb it: an agent draws its whole screen again for each size it is told, and a
/// reset drops modes the agent set and will not set again.
@MainActor
final class TerminalSwitchTests: XCTestCase {
    private let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    private func grid(_ view: LinkCTerminalView) -> [Int] {
        [view.getTerminal().cols, view.getTerminal().rows]
    }

    func testTheSameFontAgainLeavesTheTerminalAlone() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        view.useFont(font)
        view.getTerminal().feed(text: "\u{1b}[?1h")
        let before = grid(view)
        view.needsDisplay = false

        view.useFont(NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular))

        XCTAssertEqual(grid(view), before)
        XCTAssertTrue(view.getTerminal().applicationCursor, "the terminal was reset")
        XCTAssertFalse(view.needsDisplay, "nothing changed, so nothing is drawn")
    }

    func testANewFontGivesTheColumnsTheFrameHoldsAndKeepsTheModes() {
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        view.getTerminal().feed(text: "\u{1b}[?1h")

        view.useFont(NSFont.monospacedSystemFont(ofSize: 17, weight: .regular))

        let afterFont = grid(view)
        XCTAssertEqual(view.frame.size, NSSize(width: 760, height: 460))
        XCTAssertTrue(view.getTerminal().applicationCursor, "the terminal was reset")
        view.setFrameSize(NSSize(width: 400, height: 300))
        view.setFrameSize(NSSize(width: 760, height: 460))
        XCTAssertEqual(afterFont, grid(view), "the font and the frame must agree on the grid")
    }

    /// Cells sit on the screen's pixels, so a screen with other pixels gives other columns.
    func testAMoveToAScreenOfAnotherScaleMeasuresTheCellsAgain() {
        let window = ScaledWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.scale = 2
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        window.contentView?.addSubview(view)
        view.useFont(NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)) // 7.4 pt a cell: 7.5 here, 8 at 1x
        let fine = view.getTerminal().cols

        window.scale = 1
        view.viewDidChangeBackingProperties()

        XCTAssertLessThan(view.getTerminal().cols, fine)
    }

    func testAHostWithNoSizeYetLeavesTheViewAsItWas() {
        let host = TerminalHostView(frame: .zero)
        let view = SizeCountingView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))

        host.show(view)
        XCTAssertEqual(view.sizes, [])

        host.setFrameSize(NSSize(width: 300, height: 200))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.sizes, [], "it comes back at the size it had")

        host.setFrameSize(NSSize(width: 500, height: 400))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.sizes, [NSSize(width: 500, height: 400)], "one change of size, told once")
        XCTAssertEqual(view.frame, host.bounds)
    }

    func testShowingTheShownViewAgainDoesNotSizeIt() {
        let host = TerminalHostView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let view = SizeCountingView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        host.show(view)
        host.show(view)
        XCTAssertEqual(view.sizes, [])
    }
}

private final class ScaledWindow: NSWindow {
    var scale: CGFloat = 2
    override var backingScaleFactor: CGFloat { scale }
}

private final class SizeCountingView: NSView {
    private(set) var sizes: [NSSize] = []
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizes.append(newSize)
    }
}
