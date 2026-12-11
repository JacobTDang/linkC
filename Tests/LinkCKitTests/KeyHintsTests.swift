import XCTest
@testable import LinkCKit

/// The hint bar names what has focus and lists only shortcuts linkC handles there.
final class KeyHintsTests: XCTestCase {
    func testTheBadgeFollowsFocus() {
        XCTAssertEqual(FocusBadge.of(promptFocused: true, screenOpen: true, boardShowing: true, hasProject: true), .prompt)
        XCTAssertEqual(FocusBadge.of(promptFocused: false, screenOpen: true, boardShowing: true, hasProject: true), .screen)
        XCTAssertEqual(FocusBadge.of(promptFocused: false, screenOpen: false, boardShowing: true, hasProject: true), .board)
        XCTAssertEqual(FocusBadge.of(promptFocused: false, screenOpen: false, boardShowing: false, hasProject: true), .term)
        XCTAssertEqual(FocusBadge.of(promptFocused: false, screenOpen: false, boardShowing: false, hasProject: false), .screen)
        XCTAssertEqual(FocusBadge.term.rawValue, "TERM")
    }

    func testATerminalsHintsAreTheTabStripsKeys() throws {
        let hints = KeyHints.hints(for: .term)
        XCTAssertEqual(hints.map(\.keys), ["⌘K", "⌘1-9", "⌃Tab"])
        for hint in hints {
            let press = try XCTUnwrap(hint.press, hint.keys)
            XCTAssertNotNil(TabKeyMap.command(for: press, focus: .terminal), hint.keys)
        }
    }

    func testTheBoardsHintsAreKeysTheBoardOrTheStripHandle() throws {
        let hints = KeyHints.hints(for: .board)
        XCTAssertFalse(hints.isEmpty)
        for hint in hints {
            let press = try XCTUnwrap(hint.press, hint.keys)
            let handled = BoardKeyMap.command(for: press, isEditingText: false) != nil
                || TabKeyMap.command(for: press, focus: .chrome) != nil
            XCTAssertTrue(handled, hint.keys)
        }
    }

    func testThePromptsHintsAreItsFieldKeys() {
        let hints = KeyHints.hints(for: .prompt)
        XCTAssertEqual(hints.map(\.keys), ["enter", "tab", "⇧tab", "esc"])
        XCTAssertTrue(hints.allSatisfy { $0.press == nil })
    }

    func testAScreenHasNoKeysToHint() {
        XCTAssertTrue(KeyHints.hints(for: .screen).isEmpty)
    }

    func testEscIsListedOnlyWhereLinkCOwnsIt() {
        for badge in FocusBadge.allCases where badge != .prompt {
            XCTAssertFalse(KeyHints.hints(for: badge).contains { $0.keys == "esc" }, badge.rawValue)
        }
    }

    func testHintsDropFromTheRightWhenTheBarIsNarrow() {
        let hints = KeyHints.hints(for: .term) // "⌘K prompt" 9, "⌘1-9 tabs" 9, "⌃Tab next tab" 13
        XCTAssertEqual(KeyHints.fitting(hints, columns: 100).count, 3)
        XCTAssertEqual(KeyHints.fitting(hints, columns: 9 + 2 + 9).count, 2)
        XCTAssertEqual(KeyHints.fitting(hints, columns: 19).count, 1)
        XCTAssertEqual(KeyHints.fitting(hints, columns: 8).count, 0)
    }

    func testTheHintsAskForTheColumnsThatHoldThemAllAndNoMore() {
        for badge in FocusBadge.allCases {
            let hints = KeyHints.hints(for: badge)
            let columns = KeyHints.columns(hints)
            XCTAssertEqual(KeyHints.fitting(hints, columns: columns), hints, "\(badge)")
            if !hints.isEmpty { XCTAssertEqual(KeyHints.fitting(hints, columns: columns - 1).count, hints.count - 1, "\(badge)") }
        }
        XCTAssertEqual(KeyHints.columns([]), 0)
    }
}
