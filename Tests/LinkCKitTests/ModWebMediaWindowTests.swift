import Foundation
import XCTest
@testable import LinkCKit

final class ModWebMediaWindowTests: XCTestCase {
    private func file(_ path: String) -> ModWebMedia { ModWebMedia(path: path, root: "/project", mime: "image/png") }

    private func paths(_ window: ModWebMediaWindow) -> [String] { window.media.values.map(\.path).sorted() }

    func testAPathAskedForAgainKeepsItsTokenAndChangesNothing() {
        var window = ModWebMediaWindow()
        let first = window.token(for: file("a"))
        let again = window.token(for: file("a"))
        XCTAssertEqual(again.token, first.token)
        XCTAssertTrue(first.isNew)
        XCTAssertFalse(again.isNew)
        XCTAssertEqual(window.media.count, 1)
    }

    func testAFullWindowNeverRefusesAndLetsGoTheOneAskedForLongestAgo() {
        var window = ModWebMediaWindow(limit: 3)
        let a = window.token(for: file("a")).token
        for path in ["b", "c", "d"] { _ = window.token(for: file(path)) }
        XCTAssertEqual(paths(window), ["b", "c", "d"])
        XCTAssertNil(window.media[a])
    }

    func testWhatIsAskedForAgainStays() {
        var window = ModWebMediaWindow(limit: 3)
        for path in ["a", "b", "c"] { _ = window.token(for: file(path)) }
        _ = window.token(for: file("a"))
        _ = window.token(for: file("d"))
        XCTAssertEqual(paths(window), ["a", "c", "d"])
    }

    func testAPathLetGoIsGivenANewTokenWhenAskedForAgain() {
        var window = ModWebMediaWindow(limit: 1)
        let before = window.token(for: file("a")).token
        _ = window.token(for: file("b"))
        let after = window.token(for: file("a"))
        XCTAssertTrue(after.isNew)
        XCTAssertNotEqual(after.token, before)
        XCTAssertEqual(paths(window), ["a"])
    }
}
