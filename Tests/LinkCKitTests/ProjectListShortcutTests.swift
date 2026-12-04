import AppKit
import XCTest
@testable import LinkCKit

/// ⌥E shows and hides the project list: which key press it is, and when it acts.
final class ProjectListShortcutTests: XCTestCase {
    private let eKey = ProjectListShortcut.keyCode

    private func matches(_ modifiers: NSEvent.ModifierFlags, keyCode: UInt16? = nil) -> Bool {
        ProjectListShortcut.matches(modifiers: modifiers, keyCode: keyCode ?? eKey)
    }

    // MARK: - The key press

    func testTheKeyIsTheAnsiEKey() {
        XCTAssertEqual(ProjectListShortcut.keyCode, 14, "kVK_ANSI_E")
    }

    func testOptionEMatches() {
        XCTAssertTrue(matches(.option))
    }

    func testCapsLockAndFnDoNotStopIt() {
        XCTAssertTrue(matches([.option, .capsLock]))
        XCTAssertTrue(matches([.option, .function]))
        XCTAssertTrue(matches([.option, .capsLock, .function, .numericPad]))
    }

    func testAnotherModifierWithOptionIsNotTheShortcut() {
        XCTAssertFalse(matches([.option, .shift]), "⌥⇧E")
        XCTAssertFalse(matches([.option, .command]), "⌘⌥E")
        XCTAssertFalse(matches([.option, .control]), "⌃⌥E")
        XCTAssertFalse(matches([.option, .command, .shift, .control]))
    }

    func testWithoutOptionItIsNotTheShortcut() {
        XCTAssertFalse(matches([]))
        XCTAssertFalse(matches(.capsLock))
        XCTAssertFalse(matches(.command))
        XCTAssertFalse(matches(.shift))
        XCTAssertFalse(matches(.control))
    }

    func testAnotherKeyWithOptionIsNotTheShortcut() {
        XCTAssertFalse(matches(.option, keyCode: 0), "⌥A")
        XCTAssertFalse(matches(.option, keyCode: 13), "⌥W")
        XCTAssertFalse(matches(.option, keyCode: 15), "⌥R, beside E")
        XCTAssertFalse(matches(.option, keyCode: 49), "⌥Space is the panel's hotkey preset")
    }

    // MARK: - What the buttons say

    func testTheFoldButtonsHelpNamesTheShortcut() {
        XCTAssertEqual(ProjectListShortcut.hideHelp, "Hide the project list (⌥E)")
        XCTAssertEqual(ProjectListShortcut.showHelp, "Show the project list (⌥E)")
    }

    // MARK: - What it does

    private func collapsedAfter(collapsed: Bool, canFold: Bool = true, stacked: Bool = false,
                                focus: KeyFocus = .chrome) -> Bool? {
        ProjectListShortcut.collapsedAfter(collapsed: collapsed, canFold: canFold, stacked: stacked, focus: focus)
    }

    func testItHidesAShownListAndShowsAFoldedOne() {
        XCTAssertEqual(collapsedAfter(collapsed: false), true)
        XCTAssertEqual(collapsedAfter(collapsed: true), false)
    }

    func testWhereTheColumnCannotFoldTheKeyIsLeftAlone() {
        XCTAssertNil(collapsedAfter(collapsed: false, canFold: false))
        XCTAssertNil(collapsedAfter(collapsed: true, canFold: false))
    }

    func testInANarrowPanelTheKeyIsLeftAlone() {
        XCTAssertNil(collapsedAfter(collapsed: false, stacked: true))
        XCTAssertNil(collapsedAfter(collapsed: true, stacked: true))
    }

    func testATextFieldKeepsTheKey() {
        XCTAssertNil(collapsedAfter(collapsed: false, focus: .text))
        XCTAssertNil(collapsedAfter(collapsed: true, focus: .text))
    }

    func testAWebPageKeepsTheKey() {
        XCTAssertNil(collapsedAfter(collapsed: false, focus: .embedded))
        XCTAssertNil(collapsedAfter(collapsed: true, focus: .embedded))
    }

    func testATerminalAndTheRestOfLinkCDoNotKeepTheKey() {
        for focus in [KeyFocus.terminal, .chrome] {
            XCTAssertEqual(collapsedAfter(collapsed: false, focus: focus), true, "\(focus)")
            XCTAssertEqual(collapsedAfter(collapsed: true, focus: focus), false, "\(focus)")
        }
    }
}
