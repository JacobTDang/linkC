import AppKit
import XCTest
@testable import LinkCKit

@MainActor
final class LostKeysTests: XCTestCase {
    private final class Terminal: NSView { override var acceptsFirstResponder: Bool { true } }

    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [], backing: .buffered, defer: true)
    private let terminal = Terminal(), other = Terminal(), elsewhere = Terminal()

    override func setUp() async throws {
        window.contentView?.addSubview(terminal)
        window.contentView?.addSubview(other)
        window.makeFirstResponder(nil)
    }

    private func press(_ modifiers: NSEvent.ModifierFlags = [], for terminals: [NSView]) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        LostKeys.reclaim(event, in: window, for: terminals)
    }

    func testAKeyNobodyHasGoesToTheTerminalInItsWindow() throws {
        try press(for: [elsewhere, terminal])
        XCTAssertTrue(window.firstResponder === terminal)
    }

    func testWhatHasTheKeyboardKeepsIt() throws {
        window.makeFirstResponder(other)
        try press(for: [terminal])
        XCTAssertTrue(window.firstResponder === other)
    }

    func testAMenusKeyAndAWindowWithoutATerminalChangeNothing() throws {
        try press(.command, for: [terminal])
        XCTAssertTrue(window.firstResponder === window)
        try press(for: [elsewhere])
        XCTAssertTrue(window.firstResponder === window)
    }
}
