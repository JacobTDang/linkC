import AppKit
import XCTest
@testable import LinkCKit

/// ⌥Q starts and stops dictation, and Esc stops it: which key presses those are, and when linkC takes them.
final class DictationShortcutTests: XCTestCase {
    private func matches(_ modifiers: NSEvent.ModifierFlags, keyCode: UInt16 = DictationShortcut.keyCode) -> Bool {
        DictationShortcut.matches(modifiers: modifiers, keyCode: keyCode)
    }

    private func isEscape(_ modifiers: NSEvent.ModifierFlags, keyCode: UInt16 = DictationShortcut.escapeKeyCode) -> Bool {
        DictationShortcut.isEscape(modifiers: modifiers, keyCode: keyCode)
    }

    func testTheKeyIsTheAnsiQKey() {
        XCTAssertEqual(DictationShortcut.keyCode, 12, "kVK_ANSI_Q")
        XCTAssertEqual(DictationShortcut.escapeKeyCode, 53, "kVK_Escape")
    }

    func testOptionQMatchesAndCapsLockAndFnDoNotStopIt() {
        XCTAssertTrue(matches(.option))
        XCTAssertTrue(matches([.option, .capsLock, .function]))
    }

    func testAnotherModifierWithOptionIsNotTheShortcut() {
        XCTAssertFalse(matches([.option, .shift]))
        XCTAssertFalse(matches([.option, .command]))
        XCTAssertFalse(matches([.option, .control]))
    }

    func testQAloneOrAnotherKeyWithOptionIsNotTheShortcut() {
        XCTAssertFalse(matches([]))
        XCTAssertFalse(matches(.command), "⌘Q quits")
        XCTAssertFalse(matches(.option, keyCode: 14), "⌥E")
    }

    func testPlainEscapeIsEscape() {
        XCTAssertTrue(isEscape([]))
        XCTAssertTrue(isEscape(.capsLock))
    }

    func testEscapeWithAModifierIsNotEscape() {
        XCTAssertFalse(isEscape(.shift))
        XCTAssertFalse(isEscape(.option))
        XCTAssertFalse(isEscape(.command))
        XCTAssertFalse(isEscape(.control))
        XCTAssertFalse(isEscape([], keyCode: 12))
    }

    func testIdleOptionQStartsInTerminalsAndChrome() {
        XCTAssertTrue(DictationShortcut.takes(state: .idle, focus: .terminal))
        XCTAssertTrue(DictationShortcut.takes(state: .idle, focus: .chrome))
    }

    func testIdleOptionQLeavesATextFieldAndAWebPageTheirKey() {
        XCTAssertFalse(DictationShortcut.takes(state: .idle, focus: .text), "the field types its œ")
        XCTAssertFalse(DictationShortcut.takes(state: .idle, focus: .embedded))
    }

    func testOnceItIsRunningOptionQStopsItWhereverTheKeyboardIs() {
        for state in [DictationController.State.requesting, .listening, .stopping] {
            for focus in [KeyFocus.chrome, .terminal, .text, .embedded] {
                XCTAssertTrue(DictationShortcut.takes(state: state, focus: focus), "\(state) \(focus)")
            }
        }
    }
}
