import XCTest
@testable import LinkCKit

final class SessionLineTests: XCTestCase {
    func testTheProjectsOwnFolderIsNotSaidAgain() {
        XCTAssertEqual(SessionLine.words(project: "/code/shop", folder: "/code/shop", model: "Opus 5.6"), "Opus 5.6")
        XCTAssertEqual(SessionLine.words(project: "/code/shop/", folder: "/code/shop", model: "codex"), "codex")
    }

    func testAnotherFolderIsNamed() {
        XCTAssertEqual(SessionLine.words(project: "/code/shop", folder: "/code/shop/.worktrees/cart", model: "Opus 5.6"),
                       "cart · Opus 5.6")
        XCTAssertEqual(SessionLine.words(project: nil, folder: "/code/shop", model: "Opus 5.6"), "shop · Opus 5.6")
    }

    func testAShellInTheProjectsFolderHasNothingToSay() {
        XCTAssertNil(SessionLine.words(project: "/code/shop", folder: "/code/shop", model: nil))
        XCTAssertEqual(SessionLine.words(project: "/code/shop", folder: "/code/shop/web", model: nil), "web")
    }
}
