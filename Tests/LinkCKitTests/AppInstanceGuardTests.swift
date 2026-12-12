import XCTest
@testable import LinkCKit

/// The app's first decision: start, or exit before restoring or spawning anything.
final class AppInstanceGuardTests: XCTestCase {
    func testAFirstInstanceOutsideATerminalStarts() {
        XCTAssertEqual(AppInstanceGuard.decide(environment: ["HOME": "/Users/u"], ownPid: 10, runningPids: [10]), .start)
        XCTAssertEqual(AppInstanceGuard.decide(environment: [:], ownPid: 10, runningPids: []), .start)
    }

    /// Started inside a linkC terminal (a dsh tab that ran the app): never start.
    func testInsideALinkCTerminalItExits() {
        guard case .exit(let reason) = AppInstanceGuard.decide(environment: ["LINKC_SESSION": "S-1"], ownPid: 10, runningPids: [10]) else {
            return XCTFail("must exit")
        }
        XCTAssertTrue(reason.contains("LINKC_SESSION"), reason)
        XCTAssertTrue(reason.contains("S-1"), reason)
    }

    func testAnEmptySessionVariableStillCounts() {
        guard case .exit = AppInstanceGuard.decide(environment: ["LINKC_SESSION": ""], ownPid: 10, runningPids: []) else {
            return XCTFail("must exit")
        }
    }

    func testASecondInstanceExits() {
        guard case .exit(let reason) = AppInstanceGuard.decide(environment: [:], ownPid: 10, runningPids: [10, 42]) else {
            return XCTFail("must exit")
        }
        XCTAssertTrue(reason.contains("42"), reason)
    }

    /// The id build-app.sh writes into Info.plist, which `linkc open` also looks for.
    func testTheBundleIdentifierIsTheAppsOwn() {
        XCTAssertEqual(AppInstanceGuard.bundleIdentifier, "com.linkc.app")
    }
}
