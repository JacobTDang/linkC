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

    /// The setting's value on screen is the one that is written: a save replaces a value that is not true or false
    /// with the current one, and the rest of the file is kept.
    func testASaveWritesTheTogglesValueOverAValueThatIsNotTrueOrFalse() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"codeGraph":"yes","futureKey":7}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        var on = store.load()
        on.setCodeGraphEnabled(true)
        guard case .success = store.save(on) else { return XCTFail("the save was refused") }
        XCTAssertTrue(store.loaded().settings.codeGraphEnabled)
        XCTAssertNil(store.loaded().codeGraphProblem)
        XCTAssertTrue(try String(contentsOfFile: store.path, encoding: .utf8).contains("\"futureKey\" : 7"))

        try #"{"models":{},"codeGraph":"yes"}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        guard case .success = store.save(.seeded) else { return XCTFail("the save was refused") }
        XCTAssertFalse(store.load().codeGraphEnabled)
        XCTAssertFalse(try String(contentsOfFile: store.path, encoding: .utf8).contains("yes"), "the invalid value is gone")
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

    /// What is wrong is found when the file is loaded, not when a save is tried.
    func testLoadingNamesAValueThatIsNotTrueOrFalseAndAGoodFileHasNoProblem() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"codeGraph":"yes"}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        let problem = try XCTUnwrap(store.loaded().codeGraphProblem)
        XCTAssertTrue(problem.contains("\"codeGraph\" is \"yes\", not true or false"), problem)
        XCTAssertTrue(problem.contains("Code graph is off"), problem)
        XCTAssertTrue(problem.contains("writes the setting over it"), problem)

        try #"{"models":{},"codeGraph":1}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        XCTAssertTrue(try XCTUnwrap(store.loaded().codeGraphProblem).contains("\"codeGraph\" is 1, not true or false"))
        let long = String(repeating: "x", count: 500)
        try #"{"models":{},"codeGraph":["\#(long)"]}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        let shown = try XCTUnwrap(store.loaded().codeGraphProblem)
        XCTAssertTrue(shown.contains("\"codeGraph\" is [\"xxxx"), shown)
        XCTAssertTrue(shown.contains("…, not true or false"), "a long value is cut: \(shown)")
        XCTAssertLessThan(shown.count, 300)

        try #"{"models":{},"codeGraph":true}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        XCTAssertNil(store.loaded().codeGraphProblem)
        try FileManager.default.removeItem(atPath: store.path)
        XCTAssertNil(store.loaded().codeGraphProblem)
    }
}
