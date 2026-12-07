import AppKit
import XCTest
@testable import LinkCKit

/// A mod command's shortcut, in the form "opt+shift+p".
final class ModShortcutTests: XCTestCase {
    private func parse(_ text: String) throws -> ModShortcut { try ModShortcut.parse(text) }

    func testItParsesModifiersAndAKey() throws {
        let shortcut = try parse("opt+shift+p")
        XCTAssertEqual(shortcut.keyCode, 35)
        XCTAssertEqual(shortcut.modifiers, [.option, .shift])
        XCTAssertEqual(shortcut.label, "⌥⇧P")
    }

    func testModifierSpellingsAndCaseDoNotMatter() throws {
        XCTAssertEqual(try parse("Cmd+K"), try parse("command+k"))
        XCTAssertEqual(try parse("ctrl+a"), try parse("control+A"))
        XCTAssertEqual(try parse("opt+a"), try parse("alt+a"))
        XCTAssertEqual(try parse("opt+shift+p"), try parse("shift+opt+p"))
    }

    func testDigitsFunctionKeysAndNamedKeysWork() throws {
        XCTAssertEqual(try parse("cmd+1").keyCode, 18)
        XCTAssertEqual(try parse("ctrl+f5").keyCode, 96)
        XCTAssertEqual(try parse("opt+space").keyCode, 49)
        XCTAssertEqual(try parse("cmd+return").label, "⌘↩")
    }

    func testABareKeyOrShiftAloneIsRefusedSoTypingIsNeverTaken() {
        for text in ["p", "shift+p", "f5"] {
            XCTAssertThrowsError(try parse(text), text) { error in
                XCTAssertEqual((error as? ModFailure)?.message, #"shortcut "\#(text)" needs ⌘, ⌃ or ⌥ as well"#)
            }
        }
    }

    func testUnknownPartsAreNamed() {
        XCTAssertThrowsError(try parse("hyper+p")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"shortcut "hyper+p": unknown key "hyper""#)
        }
        XCTAssertThrowsError(try parse("opt+")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"shortcut "opt+" has no key"#)
        }
        XCTAssertThrowsError(try parse("opt+p+q")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"shortcut "opt+p+q" has more than one key"#)
        }
        XCTAssertThrowsError(try parse("")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"shortcut "" has no key"#)
        }
    }

    func testItMatchesTheKeyByPositionAndIgnoresCapsLockAndFn() throws {
        let shortcut = try parse("opt+shift+p")
        XCTAssertTrue(shortcut.matches(modifiers: [.option, .shift], keyCode: 35))
        XCTAssertTrue(shortcut.matches(modifiers: [.option, .shift, .capsLock, .function], keyCode: 35))
        XCTAssertFalse(shortcut.matches(modifiers: [.option], keyCode: 35))
        XCTAssertFalse(shortcut.matches(modifiers: [.option, .shift, .command], keyCode: 35))
        XCTAssertFalse(shortcut.matches(modifiers: [.option, .shift], keyCode: 36))
    }

    func testLinkCsOwnShortcutsAreTaken() throws {
        for text in ["cmd+k", "opt+e", "cmd+1", "cmd+9", "ctrl+tab", "cmd+w", "cmd+q", "cmd+c", "cmd+shift+l", "opt+space"] {
            XCTAssertTrue(ModShortcut.builtIn.contains(try parse(text)), "\(text) should be taken")
        }
        XCTAssertFalse(ModShortcut.builtIn.contains(try parse("opt+shift+p")))
        XCTAssertEqual(ModShortcut.builtIn.count, ModShortcut.takenNames.count, "every taken shortcut must parse, and none repeat")
    }
}
