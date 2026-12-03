import XCTest
@testable import LinkCKit

final class ShownActivityTests: XCTestCase {
    func testAWorkingSessionShowsItsAction() throws {
        let shown = try XCTUnwrap(ShownActivity(activity: "Read the panel's drag gate", state: .working))
        XCTAssertEqual(shown.text, "Read the panel's drag gate")
    }

    func testAPermissionWaitShowsItsLine() throws {
        let shown = try XCTUnwrap(ShownActivity(activity: "Permission required", state: .waitingPermission))
        XCTAssertEqual(shown.text, "Permission required")
    }

    func testEveryOtherStateShowsNoAction() {
        for state in SessionState.allCases where state != .working && state != .waitingPermission {
            XCTAssertNil(ShownActivity(activity: "$ swift test", state: state), "\(state) shows no action")
        }
    }

    func testNoActionShowsNothing() {
        XCTAssertNil(ShownActivity(activity: nil, state: .working))
        XCTAssertNil(ShownActivity(activity: "", state: .working))
        XCTAssertNil(ShownActivity(activity: "  \n", state: .working))
    }

    func testTheTextIsTrimmed() {
        XCTAssertEqual(ShownActivity(activity: "  ▸ Final fix wave \n", state: .working)?.text, "▸ Final fix wave")
    }
}
