import XCTest
@testable import LinkCKit

final class AgentModelStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testMissingFileLoadsTheSeededMapping() {
        XCTAssertEqual(AgentModelStore(directory: dir).load(), AgentModelSettings.seeded)
    }

    func testSavedEditsAreReadBack() throws {
        let store = AgentModelStore(directory: dir)
        var settings = AgentModelSettings.seeded
        settings.setModel("gpt-7-nova", for: .codex, tier: .deep)
        store.save(settings)
        XCTAssertEqual(AgentModelStore(directory: dir).load().model(for: .codex, tier: .deep), "gpt-7-nova")
    }

    func testAnUnreadableFileLoadsTheSeededMappingAndKeepsTheBadFile() throws {
        let store = AgentModelStore(directory: dir)
        try "{ not json".write(toFile: store.path, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.load(), AgentModelSettings.seeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.path), "A corrupt file is never deleted under the user")
    }

    func testACorruptFileIsNotOverwrittenBySave() throws {
        let store = AgentModelStore(directory: dir)
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: URL(fileURLWithPath: store.path))
        _ = store.load()

        var edited = AgentModelSettings.seeded
        edited.setModel("gpt-7-nova", for: .codex, tier: .deep)
        store.save(edited)

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.path)), corrupt,
                       "a file we could not read is never replaced under the user")
    }

    func testASavedFileKeepsAnUnknownTopLevelKeyFromANewerBuild() throws {
        let store = AgentModelStore(directory: dir)
        let newerBuildJSON = """
        {"models":{"codex":{"light":"gpt-5.6-luna","standard":"gpt-5.6-sol","deep":"gpt-6-astra"}},
         "defaultTiers":{"codex":"standard"},
         "futureField":"futureValue"}
        """
        try newerBuildJSON.write(toFile: store.path, atomically: true, encoding: .utf8)

        var settings = store.load()
        settings.setModel("gpt-7-nova", for: .codex, tier: .deep)
        guard case .success = store.save(settings) else {
            return XCTFail("expected the save to succeed")
        }

        let raw = try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: store.path))) as? [String: Any]
        XCTAssertEqual(raw?["futureField"] as? String, "futureValue",
                       "an unknown key from a newer build survives a save")
        XCTAssertEqual(AgentModelStore(directory: dir).load().model(for: .codex, tier: .deep), "gpt-7-nova")
    }

    func testAFileMissingAnOptionalFieldLoadsWithItsDefault() throws {
        let store = AgentModelStore(directory: dir)
        // "deep" is deliberately NOT the seeded value, so a wholesale fallback to `.seeded`
        // (the bug this guards against) is distinguishable from correctly keeping "models" and
        // only defaulting the missing "defaultTiers".
        let json = """
        {"models":{"codex":{"light":"gpt-5.6-luna","standard":"gpt-5.6-sol","deep":"gpt-9-testonly"}}}
        """
        try json.write(toFile: store.path, atomically: true, encoding: .utf8)

        let settings = store.load()
        XCTAssertEqual(settings.model(for: .codex, tier: .deep), "gpt-9-testonly",
                       "the field that IS present still loads, rather than falling back to seeded entirely")
        XCTAssertEqual(settings.defaultTier(for: .codex), .standard,
                       "the missing \"defaultTiers\" field takes its default")
        XCTAssertEqual(settings.effort(for: .codex, tier: .deep), .high,
                       "a file saved before efforts existed still gets the seeded effort table")
    }

    func testSavedEffortsAreReadBack() throws {
        let store = AgentModelStore(directory: dir)
        var settings = AgentModelSettings.seeded
        settings.setEffort(.max, for: .claude, tier: .deep)
        guard case .success = store.save(settings) else {
            return XCTFail("expected the save to succeed")
        }
        XCTAssertEqual(AgentModelStore(directory: dir).load().effort(for: .claude, tier: .deep), .max)
    }

    /// An effort this build does not know, a typo or the wrong case, is refused the way a malformed
    /// `models` entry is: load keeps the seeded mapping rather than read the rest of the file and run
    /// the tier on a default effort, and save will not overwrite the file.
    func testAnUnknownStoredEffortIsRefusedLikeAMalformedModelsEntry() throws {
        for bad in ["hgih", "High"] {
            let store = AgentModelStore(directory: dir)
            let text = #"{"models":{"claude":{"deep":"sonnet"}},"efforts":{"claude":{"deep":"\#(bad)"}}}"#
            try text.write(toFile: store.path, atomically: true, encoding: .utf8)

            XCTAssertEqual(store.load().model(for: .claude, tier: .deep), "opus",
                           "\(bad): the file is not read, so its sonnet does not replace the seeded opus")
            guard case .failure(let refusal) = store.save(AgentModelSettings.seeded) else {
                XCTFail("\(bad): expected the save to be refused")
                continue
            }
            XCTAssertEqual(
                refusal.description,
                "models.json can't be read: efforts.claude.deep is \"\(bad)\", not one of low, medium, high, xhigh, max. Fix or move the file.")
            XCTAssertEqual(try String(contentsOfFile: store.path, encoding: .utf8), text, "\(bad): the file is kept")
        }
    }

    func testAnUnreadableFileRefusesTheSaveWithTheExactMessage() throws {
        let store = AgentModelStore(directory: dir)
        try "{ not json".write(toFile: store.path, atomically: true, encoding: .utf8)

        guard case .failure(let refusal) = store.save(AgentModelSettings.seeded) else {
            return XCTFail("expected the save to be refused")
        }
        XCTAssertTrue(refusal.description.hasPrefix("models.json can't be read: "), refusal.description)
        XCTAssertTrue(refusal.description.hasSuffix(". Fix or move the file."), refusal.description)
    }

    func testAFileWithNoReadPermissionIsNeitherMisreadNorOverwritten() throws {
        guard getuid() != 0 else {
            throw XCTSkip("root ignores POSIX read permissions, so this cannot be exercised as root")
        }
        let store = AgentModelStore(directory: dir)
        var original = AgentModelSettings.seeded
        original.setModel("gpt-hand-edited", for: .codex, tier: .deep)
        let originalBytes = try JSONEncoder().encode(original)
        try originalBytes.write(to: URL(fileURLWithPath: store.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path) }

        XCTAssertEqual(store.load(), AgentModelSettings.seeded,
                       "a file that exists but cannot be read still yields a usable mapping")

        var edited = AgentModelSettings.seeded
        edited.setModel("gpt-7-nova", for: .codex, tier: .deep)
        store.save(edited)

        // Restore read permission ourselves before verifying — the deferred restore is only a
        // cleanup safety net and runs after this point.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: store.path)), originalBytes,
                       "a file we have no permission to read is never replaced under the user")
    }

    func testGrokIsSeededOnGrok47WithStandardAsItsDefault() {
        let seeded = AgentModelSettings.seeded
        XCTAssertEqual(seeded.model(for: .grok, tier: .light), "grok-4.7-low")
        XCTAssertEqual(seeded.model(for: .grok, tier: .standard), "grok-4.7-medium")
        XCTAssertEqual(seeded.model(for: .grok, tier: .deep), "grok-4.7-xhigh")
        XCTAssertEqual(seeded.defaultTier(for: .grok), .standard)
    }

    /// A models.json saved before Grok existed names no Grok tiers. Loading it must still give
    /// Grok its seeded models, or every delegation to Grok would be refused.
    func testAFileSavedBeforeGrokExistedLoadsGrokFromTheSeed() throws {
        let store = AgentModelStore(directory: dir)
        let json = """
        {"models":{"codex":{"light":"gpt-5.6-luna","standard":"gpt-5.6-sol","deep":"gpt-9-testonly"}},
         "defaultTiers":{"codex":"deep"}}
        """
        try json.write(toFile: store.path, atomically: true, encoding: .utf8)

        let settings = store.load()
        XCTAssertEqual(settings.model(for: .grok, tier: .standard), "grok-4.7-medium")
        XCTAssertEqual(settings.defaultTier(for: .grok), .standard)
        XCTAssertEqual(settings.model(for: .codex, tier: .deep), "gpt-9-testonly", "an agent the file names keeps the file's models")
        XCTAssertEqual(settings.defaultTier(for: .codex), .deep)
    }

    /// An agent the file does name keeps exactly what the file says: an emptied tier stays
    /// empty instead of being refilled from the seed.
    func testASavedGrokMappingIsNotRefilledFromTheSeed() throws {
        let store = AgentModelStore(directory: dir)
        let json = """
        {"models":{"grok":{"light":"","standard":"grok-4.7-high-fast"}},"defaultTiers":{"grok":"light"}}
        """
        try json.write(toFile: store.path, atomically: true, encoding: .utf8)

        let settings = store.load()
        XCTAssertNil(settings.model(for: .grok, tier: .light))
        XCTAssertEqual(settings.model(for: .grok, tier: .standard), "grok-4.7-high-fast")
        XCTAssertNil(settings.model(for: .grok, tier: .deep))
        XCTAssertEqual(settings.defaultTier(for: .grok), .light)
    }

    /// OpenCode opens on Light, DeepSeek V4.1 Flash.
    func testOpenCodeIsSeededOnFreeModelsWithLightAsItsDefault() {
        let seeded = AgentModelSettings.seeded
        XCTAssertEqual(seeded.model(for: .opencode, tier: .light), "opencode/deepseek-v4.1-flash-free")
        XCTAssertEqual(seeded.model(for: .opencode, tier: .standard), "opencode/big-pickle")
        XCTAssertEqual(seeded.model(for: .opencode, tier: .deep), "opencode/nemotron-3.5-super-vl-free")
        XCTAssertEqual(seeded.defaultTier(for: .opencode), .light)
    }

    /// A models.json saved before OpenCode existed names no OpenCode tiers. Loading it must still
    /// give OpenCode its seeded models, or every delegation to OpenCode would be refused.
    func testAFileSavedBeforeOpenCodeExistedLoadsOpenCodeFromTheSeed() throws {
        let store = AgentModelStore(directory: dir)
        let json = """
        {"models":{"grok":{"light":"grok-4.7-low","standard":"grok-4.7-medium","deep":"grok-4.7-xhigh"}},
         "defaultTiers":{"grok":"standard"}}
        """
        try json.write(toFile: store.path, atomically: true, encoding: .utf8)

        let settings = store.load()
        XCTAssertEqual(settings.model(for: .opencode, tier: .standard), "opencode/big-pickle")
        XCTAssertEqual(settings.defaultTier(for: .opencode), .light)
    }

    func testKiloIsSeededOnFreeModelsWithStandardAsItsDefault() {
        let seeded = AgentModelSettings.seeded
        XCTAssertEqual(seeded.model(for: .kilo, tier: .light), "kilo/nvidia/nemotron-3.5-lightning:free")
        XCTAssertEqual(seeded.model(for: .kilo, tier: .standard), "kilo/kilo-auto/free")
        XCTAssertEqual(seeded.model(for: .kilo, tier: .deep), "kilo/nvidia/nemotron-3-ultra-550b-a55b:free")
        XCTAssertEqual(seeded.defaultTier(for: .kilo), .standard)
    }

    /// A models.json saved before Kilo existed names no Kilo tiers. Loading it must still give
    /// Kilo its seeded models, or every delegation to Kilo would be refused.
    func testAFileSavedBeforeKiloExistedLoadsKiloFromTheSeed() throws {
        let store = AgentModelStore(directory: dir)
        let json = """
        {"models":{"grok":{"light":"grok-4.7-low","standard":"grok-4.7-medium","deep":"grok-4.7-xhigh"}},
         "defaultTiers":{"grok":"standard"}}
        """
        try json.write(toFile: store.path, atomically: true, encoding: .utf8)

        let settings = store.load()
        XCTAssertEqual(settings.model(for: .kilo, tier: .standard), "kilo/kilo-auto/free")
        XCTAssertEqual(settings.defaultTier(for: .kilo), .standard)
    }
}
