import XCTest
@testable import LinkCKit

/// Which repo mods the user trusts, and which mods they turned off. A trust answer holds for one
/// (project, mod name, version, permissions) and nothing else.
@MainActor
final class ModTrustStoreTests: XCTestCase {
    nonisolated(unsafe) private var defaults: UserDefaults!

    override func setUp() {
        defaults = InMemoryUserDefaults()
    }

    private func manifest(version: String = "1.0.0", permissions: [ModPermission] = [.tab, .data]) -> ModManifest {
        ModManifest(name: "progress", version: version, permissions: permissions)
    }

    private let project = "/work/roblox-automation"

    func testAModNobodyAnsweredAboutAsks() {
        let store = ModTrustStore(defaults: defaults)
        XCTAssertNil(store.answer(for: manifest(), in: project))
    }

    func testATrustedModIsTrustedAgainAfterARelaunch() {
        ModTrustStore(defaults: defaults).record(.trusted, for: manifest(), in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), in: project), .trusted)
    }

    func testANewVersionAsksAgain() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(version: "1.0.0"), in: project)
        XCTAssertNil(store.answer(for: manifest(version: "1.0.1"), in: project))
    }

    func testChangedPermissionsAskAgain() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(permissions: [.tab]), in: project)
        XCTAssertNil(store.answer(for: manifest(permissions: [.tab, .fsRead]), in: project))
        XCTAssertEqual(store.answer(for: manifest(permissions: [.tab]), in: project), .trusted)
    }

    func testTheSamePermissionsInAnotherOrderAreTheSameAnswer() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(permissions: [.tab, .data]), in: project)
        XCTAssertEqual(store.answer(for: manifest(permissions: [.data, .tab]), in: project), .trusted)
    }

    func testADeclineIsKeptButLiftsOnTheNextVersion() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.declined, for: manifest(version: "1.0.0"), in: project)
        XCTAssertEqual(store.answer(for: manifest(version: "1.0.0"), in: project), .declined)
        XCTAssertNil(store.answer(for: manifest(version: "2.0.0"), in: project), "a changed mod is asked about again")
    }

    func testTrustingLaterReplacesADecline() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.declined, for: manifest(), in: project)
        store.record(.trusted, for: manifest(), in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), in: project), .trusted)
    }

    func testTrustIsPerProject() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), in: project)
        XCTAssertNil(store.answer(for: manifest(), in: "/work/another-repo"))
    }

    func testTrustIsPerModName() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), in: project)
        XCTAssertNil(store.answer(for: ModManifest(name: "other", version: "1.0.0", permissions: [.tab, .data]), in: project))
    }

    func testAProjectPathIsKeptInItsCanonicalForm() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-trust-\(UUID().uuidString)")
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), in: real.path)
        XCTAssertEqual(store.answer(for: manifest(), in: root.appendingPathComponent("link").path), .trusted)
    }

    func testTurningAModOffIsRememberedPerMod() {
        let store = ModTrustStore(defaults: defaults)
        let user = ModID(scope: .user, name: "sounds")
        let repo = ModID(scope: .repo(project: project), name: "sounds")
        XCTAssertFalse(store.isTurnedOff(user))
        store.setTurnedOff(true, user)
        XCTAssertTrue(ModTrustStore(defaults: defaults).isTurnedOff(user))
        XCTAssertFalse(ModTrustStore(defaults: defaults).isTurnedOff(repo))
        store.setTurnedOff(false, user)
        XCTAssertFalse(ModTrustStore(defaults: defaults).isTurnedOff(user))
    }

    // MARK: - Unreadable saved state

    private let garbage = Data("this is not json".utf8)

    func testStateThatCannotBeReadIsReportedAndLeftWhereItIs() {
        defaults.set(garbage, forKey: ModTrustStore.key)
        let store = ModTrustStore(defaults: defaults)
        XCTAssertNotNil(store.unreadable)
        XCTAssertTrue(store.unreadable?.hasPrefix("the saved answers about mods cannot be read") == true, store.unreadable ?? "")

        // Nothing may write over it while it is unresolved.
        store.record(.trusted, for: manifest(), in: project)
        store.setTurnedOff(true, ModID(scope: .user, name: "x"))
        XCTAssertEqual(defaults.data(forKey: ModTrustStore.key), garbage)
    }

    func testSettingItAsideKeepsTheOldDataUnderANewName() throws {
        defaults.set(garbage, forKey: ModTrustStore.key)
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        let store = ModTrustStore(defaults: defaults, now: { moment })

        let aside = try store.setAsideUnreadable()

        XCTAssertEqual(aside, "modTrust.corrupt-20270115T080000Z")
        XCTAssertEqual(defaults.data(forKey: aside), garbage, "kept, not deleted")
        XCTAssertNil(defaults.data(forKey: ModTrustStore.key))
        XCTAssertNil(store.unreadable)
        store.record(.trusted, for: manifest(), in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), in: project), .trusted)
        XCTAssertEqual(defaults.data(forKey: aside), garbage, "and left alone after")
    }

    func testThereIsNothingToSetAsideWhenTheStateIsFine() {
        XCTAssertThrowsError(try ModTrustStore(defaults: defaults).setAsideUnreadable())
    }
}
