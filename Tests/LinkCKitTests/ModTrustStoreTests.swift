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
    private let code = "code-v1"

    func testAModNobodyAnsweredAboutAsks() {
        let store = ModTrustStore(defaults: defaults)
        XCTAssertNil(store.answer(for: manifest(), codeHash: code, in: project))
    }

    func testATrustedModIsTrustedAgainAfterARelaunch() {
        ModTrustStore(defaults: defaults).record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), codeHash: code, in: project), .trusted)
    }

    func testANewVersionAsksAgain() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(version: "1.0.0"), codeHash: code, in: project)
        XCTAssertNil(store.answer(for: manifest(version: "1.0.1"), codeHash: code, in: project))
    }

    func testChangedPermissionsAskAgain() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(permissions: [.tab]), codeHash: code, in: project)
        XCTAssertNil(store.answer(for: manifest(permissions: [.tab, .fsRead]), codeHash: code, in: project))
        XCTAssertEqual(store.answer(for: manifest(permissions: [.tab]), codeHash: code, in: project), .trusted)
    }

    func testTheSamePermissionsInAnotherOrderAreTheSameAnswer() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(permissions: [.tab, .data]), codeHash: code, in: project)
        XCTAssertEqual(store.answer(for: manifest(permissions: [.data, .tab]), codeHash: code, in: project), .trusted)
    }

    func testADeclineIsKeptButLiftsOnTheNextVersion() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.declined, for: manifest(version: "1.0.0"), codeHash: code, in: project)
        XCTAssertEqual(store.answer(for: manifest(version: "1.0.0"), codeHash: code, in: project), .declined)
        XCTAssertNil(store.answer(for: manifest(version: "2.0.0"), codeHash: code, in: project), "a changed mod is asked about again")
    }

    func testChangedCodeAsksAgain() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), codeHash: "code-v1", in: project)
        XCTAssertEqual(store.answer(for: manifest(), codeHash: "code-v1", in: project), .trusted)
        XCTAssertNil(store.answer(for: manifest(), codeHash: "code-v2", in: project))
    }

    func testADeclineIsLiftedByChangedCodeToo() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.declined, for: manifest(), codeHash: "code-v1", in: project)
        XCTAssertEqual(store.answer(for: manifest(), codeHash: "code-v1", in: project), .declined)
        XCTAssertNil(store.answer(for: manifest(), codeHash: "code-v2", in: project))
    }

    func testTheCodeHashIsKeptAcrossARelaunch() {
        ModTrustStore(defaults: defaults).record(.trusted, for: manifest(), codeHash: "code-v1", in: project)
        let again = ModTrustStore(defaults: defaults)
        XCTAssertEqual(again.answer(for: manifest(), codeHash: "code-v1", in: project), .trusted)
        XCTAssertNil(again.answer(for: manifest(), codeHash: "code-v2", in: project))
    }

    /// An answer saved before the code hash existed: the same JSON the old build wrote.
    private func seedOldAnswer(_ answer: String) throws {
        let old = """
        { "answers": { "\(project)": { "progress": {
            "version": "1.0.0", "permissionsHash": "\(manifest().permissionsHash)", "answer": "\(answer)" } } },
          "turnedOff": [] }
        """
        defaults.set(Data(old.utf8), forKey: ModTrustStore.key)
    }

    func testAnAnswerSavedBeforeTheCodeHashExistedCountsAsNotAsked() throws {
        try seedOldAnswer("trusted")
        let store = ModTrustStore(defaults: defaults)
        XCTAssertNil(store.unreadable, "the old data still reads")
        XCTAssertNil(store.answer(for: manifest(), codeHash: code, in: project))
        XCTAssertNil(store.answerBeforeCodeChanged(for: manifest(), codeHash: code, in: project),
                     "nothing says the code changed: it was never recorded")
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), codeHash: code, in: project), .trusted)
    }

    func testTurnedOffModsSurviveTheOldFormat() throws {
        let old = #"{ "answers": {}, "turnedOff": ["user/sounds"] }"#
        defaults.set(Data(old.utf8), forKey: ModTrustStore.key)
        XCTAssertTrue(ModTrustStore(defaults: defaults).isTurnedOff(ModID(scope: .user, name: "sounds")))
    }

    func testTheEarlierAnswerIsReportedWhenOnlyTheCodeChanged() {
        let store = ModTrustStore(defaults: defaults)
        XCTAssertNil(store.answerBeforeCodeChanged(for: manifest(), codeHash: "code-v1", in: project), "never asked")
        store.record(.trusted, for: manifest(), codeHash: "code-v1", in: project)
        XCTAssertNil(store.answerBeforeCodeChanged(for: manifest(), codeHash: "code-v1", in: project), "nothing changed")
        XCTAssertEqual(store.answerBeforeCodeChanged(for: manifest(), codeHash: "code-v2", in: project), .trusted)
        store.record(.declined, for: manifest(), codeHash: "code-v2", in: project)
        XCTAssertEqual(store.answerBeforeCodeChanged(for: manifest(), codeHash: "code-v3", in: project), .declined)
        XCTAssertNil(store.answerBeforeCodeChanged(for: manifest(), codeHash: "code-v3", in: "/work/another-repo"))
    }

    func testTrustingLaterReplacesADecline() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.declined, for: manifest(), codeHash: code, in: project)
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), codeHash: code, in: project), .trusted)
    }

    func testTrustIsPerProject() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertNil(store.answer(for: manifest(), codeHash: code, in: "/work/another-repo"))
    }

    func testTrustIsPerModName() {
        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertNil(store.answer(for: ModManifest(name: "other", version: "1.0.0", permissions: [.tab, .data]), codeHash: code, in: project))
    }

    func testAProjectPathIsKeptInItsCanonicalForm() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-trust-\(UUID().uuidString)")
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ModTrustStore(defaults: defaults)
        store.record(.trusted, for: manifest(), codeHash: code, in: real.path)
        XCTAssertEqual(store.answer(for: manifest(), codeHash: code, in: root.appendingPathComponent("link").path), .trusted)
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
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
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
        store.record(.trusted, for: manifest(), codeHash: code, in: project)
        XCTAssertEqual(ModTrustStore(defaults: defaults).answer(for: manifest(), codeHash: code, in: project), .trusted)
        XCTAssertEqual(defaults.data(forKey: aside), garbage, "and left alone after")
    }

    func testThereIsNothingToSetAsideWhenTheStateIsFine() {
        XCTAssertThrowsError(try ModTrustStore(defaults: defaults).setAsideUnreadable())
    }
}
