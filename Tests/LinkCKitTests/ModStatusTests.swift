import XCTest
@testable import LinkCKit

/// What Settings > Mods says about a mod, as words: kept out of the view so it is tested.
final class ModStatusTests: XCTestCase {
    private func status(
        scope: ModScope = .user, state: ModState = .on, permissions: [ModPermission] = [], error: String? = nil
    ) -> ModStatus {
        ModStatus(
            id: ModID(scope: scope, name: "progress"), state: state, lastError: error, version: "1.2", description: nil,
            permissions: permissions, folder: URL(fileURLWithPath: "/tmp/progress"))
    }

    func testAUserModIsScopedUserAndARepoModNamesItsProject() {
        XCTAssertEqual(status().scopeLabel, "user")
        XCTAssertEqual(status(scope: .repo(project: "/work/roblox-automation")).scopeLabel, "repo roblox-automation")
    }

    func testEachStateHasItsWord() {
        XCTAssertEqual(
            [ModState.on, .off, .declined, .error].map { status(state: $0).stateLabel },
            ["on", "off", "declined", "error"])
    }

    func testPermissionsAreListedByName() {
        XCTAssertEqual(status(permissions: [.tab, .sessionsSend, .fsRead]).permissionsLabel, "tab, sessions:send, fs:read")
        XCTAssertEqual(status(permissions: []).permissionsLabel, "no permissions")
    }

    func testOnlyAModThatIsOnIsToggledOn() {
        XCTAssertTrue(status(state: .on).isOn)
        XCTAssertFalse(status(state: .off).isOn)
        XCTAssertFalse(status(state: .error, error: "mod progress: boom (index.ts:1)").isOn)
    }

    func testADeclinedModOffersTrustAndNoToggle() {
        let declined = status(scope: .repo(project: "/work/r"), state: .declined)
        XCTAssertTrue(declined.canTrust)
        XCTAssertFalse(declined.canToggle, "the way to run it is to trust it")
        XCTAssertFalse(status(state: .off).canTrust)
        XCTAssertTrue(status(state: .off).canToggle)
        XCTAssertTrue(status(state: .error).canToggle, "turning a failed mod on tries it again")
    }
}
