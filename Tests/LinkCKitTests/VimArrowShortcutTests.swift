import AppKit
import XCTest
@testable import LinkCKit

final class VimArrowShortcutTests: XCTestCase {
    func testOptionHJKLMapToDirections() {
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 4), .left)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 38), .down)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 40), .up)
        XCTAssertEqual(VimArrowShortcut.direction(modifiers: .option, keyCode: 37), .right)
    }

    func testOptionWAndUMapToDeleteAndUndo() {
        XCTAssertEqual(VimArrowShortcut.action(modifiers: .option, keyCode: 13), .delete)
        XCTAssertEqual(VimArrowShortcut.action(modifiers: .option, keyCode: 32), .undo)
    }

    func testOtherModifiersAreLeftAlone() {
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [], keyCode: 4))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [.option, .shift], keyCode: 4))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [.command, .option], keyCode: 4))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: [.control, .option], keyCode: 38))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .command, keyCode: 40))
    }

    func testUnrelatedKeyCodesReturnNil() {
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .option, keyCode: 0))
        XCTAssertNil(VimArrowShortcut.direction(modifiers: .option, keyCode: 14))
    }

    func testNextIDWrapsForwardAndBackward() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(VimArrowShortcut.nextID(in: ids, current: "a", forward: true), "b")
        XCTAssertEqual(VimArrowShortcut.nextID(in: ids, current: "c", forward: true), "a")
        XCTAssertEqual(VimArrowShortcut.nextID(in: ids, current: "a", forward: false), "c")
        XCTAssertEqual(VimArrowShortcut.nextID(in: ids, current: "b", forward: false), "a")
    }

    func testNextIDHandlesEmptyAndMissingSelection() {
        XCTAssertNil(VimArrowShortcut.nextID(in: [], current: "a", forward: true))
        XCTAssertEqual(VimArrowShortcut.nextID(in: ["a", "b"], current: nil, forward: true), "a")
        XCTAssertEqual(VimArrowShortcut.nextID(in: ["a", "b"], current: nil, forward: false), "b")
        XCTAssertEqual(VimArrowShortcut.nextID(in: ["a", "b"], current: "z", forward: true), "a")
    }
}
