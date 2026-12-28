import AppKit
import XCTest
@testable import LinkCKit

final class VimArrowShortcutTests: XCTestCase {
    func testOptionHJKLMapToVimArrows() {
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 4), .left)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 38), .down)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 40), .up)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 37), .right)
    }

    func testOptionShiftPreservesArrowMapping() {
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: [.option, .shift], keyCode: 4), .left)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: [.option, .shift], keyCode: 38), .down)
    }

    func testOtherModifiersAreLeftAlone() {
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [], keyCode: 4))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [.command, .option], keyCode: 4))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [.control, .option], keyCode: 38))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .command, keyCode: 40))
    }

    func testUnrelatedKeyCodesReturnNil() {
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .option, keyCode: 0))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .option, keyCode: 14))
    }

    func testTranslatedModifiersStripOptionAndKeepShift() {
        let plain = VimArrowShortcut.translatedModifiers(from: .option)
        XCTAssertFalse(plain.contains(.option))
        XCTAssertTrue(plain.contains(.numericPad))
        XCTAssertTrue(plain.contains(.function))

        let shifted = VimArrowShortcut.translatedModifiers(from: [.option, .shift])
        XCTAssertFalse(shifted.contains(.option))
        XCTAssertTrue(shifted.contains(.shift))
        XCTAssertTrue(shifted.contains(.numericPad))
        XCTAssertTrue(shifted.contains(.function))
    }

    func testArrowKeyCodesAndCharacters() {
        XCTAssertEqual(VimArrowShortcut.Direction.left.arrowKeyCode, 123)
        XCTAssertEqual(VimArrowShortcut.Direction.right.arrowKeyCode, 124)
        XCTAssertEqual(VimArrowShortcut.Direction.down.arrowKeyCode, 125)
        XCTAssertEqual(VimArrowShortcut.Direction.up.arrowKeyCode, 126)

        XCTAssertEqual(VimArrowShortcut.Direction.left.character, String(UnicodeScalar(NSLeftArrowFunctionKey)!))
        XCTAssertEqual(VimArrowShortcut.Direction.down.character, String(UnicodeScalar(NSDownArrowFunctionKey)!))
        XCTAssertEqual(VimArrowShortcut.Direction.up.character, String(UnicodeScalar(NSUpArrowFunctionKey)!))
        XCTAssertEqual(VimArrowShortcut.Direction.right.character, String(UnicodeScalar(NSRightArrowFunctionKey)!))
    }
}
