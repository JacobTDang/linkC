import AppKit
import XCTest
@testable import LinkCKit

final class NavigationShortcutTests: XCTestCase {
    func testOptionAOptionSAndOptionDMatchByKeyPosition() {
        XCTAssertEqual(NavigationShortcut.action(modifiers: .option, keyCode: 0), .back)
        XCTAssertEqual(NavigationShortcut.action(modifiers: .option, keyCode: 1), .attention)
        XCTAssertEqual(NavigationShortcut.action(modifiers: .option, keyCode: 2), .forward)
    }

    func testOtherKeysAndModifierCombinationsAreNotTaken() {
        XCTAssertNil(NavigationShortcut.action(modifiers: [], keyCode: 0))
        XCTAssertNil(NavigationShortcut.action(modifiers: [.option, .shift], keyCode: 1))
        XCTAssertNil(NavigationShortcut.action(modifiers: [.option, .command], keyCode: 2))
        XCTAssertNil(NavigationShortcut.action(modifiers: .option, keyCode: 3))
    }

    func testCapsLockAndFunctionDoNotStopTheShortcuts() {
        XCTAssertEqual(NavigationShortcut.action(modifiers: [.option, .capsLock], keyCode: 0), .back)
        XCTAssertEqual(NavigationShortcut.action(modifiers: [.option, .function], keyCode: 1), .attention)
    }

    func testLabelsNameAllThreeKeys() {
        XCTAssertEqual(NavigationShortcut.hints.map(\.keys), ["⌥A", "⌥S", "⌥D"])
    }
}
