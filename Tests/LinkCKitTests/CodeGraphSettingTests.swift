import XCTest
@testable import LinkCKit

/// The Code graph setting lives in `models.json`, the file `linkc-mcp` reads on every call.
final class CodeGraphSettingTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-code-graph-setting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testItIsOffUntilTurnedOn() {
        XCTAssertFalse(AgentModelSettings.seeded.codeGraphEnabled)
        var settings = AgentModelSettings.seeded
        settings.setCodeGraphEnabled(true)
        XCTAssertTrue(settings.codeGraphEnabled)
        settings.setCodeGraphEnabled(false)
        XCTAssertEqual(settings, .seeded)
    }

    func testAFileWithoutTheKeyReadsAsOff() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{}}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        XCTAssertFalse(store.load().codeGraphEnabled)
    }

    func testTheSettingIsReadBackFromTheFileAndTurnedOffAgain() {
        let store = AgentModelStore(directory: dir)
        var on = AgentModelSettings.seeded
        on.setCodeGraphEnabled(true)
        store.save(on)
        XCTAssertTrue(AgentModelStore(directory: dir).load().codeGraphEnabled)
        store.save(.seeded)
        XCTAssertFalse(AgentModelStore(directory: dir).load().codeGraphEnabled)
    }

    func testTheSettingIsKeptThroughASaveOfSomethingElse() {
        let store = AgentModelStore(directory: dir)
        var on = AgentModelSettings.seeded
        on.setCodeGraphEnabled(true)
        store.save(on)
        var edited = store.load()
        edited.setEnabled(false, for: .grok)
        store.save(edited)
        XCTAssertTrue(store.load().codeGraphEnabled)
    }

    func testAValueThatIsNotTrueOrFalseIsNotOverwritten() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"codeGraph":"yes"}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        guard case .failure = store.save(.seeded) else { return XCTFail("a file that cannot be read was overwritten") }
    }

    /// A value of the wrong type is that setting's problem alone: the model tiers around it are kept.
    func testAValueThatIsNotTrueOrFalseKeepsTheModelTiersAndReadsAsOff() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{"codex":{"light":"x-light","standard":"x-standard","deep":"x-deep"}},"defaultTiers":{"codex":"deep"},"codeGraph":"yes"}"#
            .write(toFile: store.path, atomically: true, encoding: .utf8)
        let loaded = store.load()
        XCTAssertEqual(loaded.model(for: .codex, tier: .standard), "x-standard")
        XCTAssertEqual(loaded.model(for: .codex, tier: .deep), "x-deep")
        XCTAssertEqual(loaded.defaultTiers["codex"], "deep")
        XCTAssertFalse(loaded.codeGraphEnabled)
    }

    func testTheRefusalNamesTheKeyThatCannotBeRead() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"codeGraph":"yes"}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        guard case .failure(let refusal) = store.save(.seeded) else { return XCTFail("the file was overwritten") }
        XCTAssertTrue(refusal.description.contains("\"codeGraph\" is not true or false"), refusal.description)
        XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), #"{"models":{},"codeGraph":"yes"}"#)
    }
}
