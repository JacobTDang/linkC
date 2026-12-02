import XCTest
@testable import LinkCKit

/// linkC's own preferences — UserDefaults-backed, injectable suite so tests never touch the
/// real domain. Launch-at-login is deliberately NOT here (the system owns that state).
@MainActor
final class AppPreferencesTests: XCTestCase {

    nonisolated(unsafe) private var defaults: UserDefaults!

    override func setUp() {
        defaults = InMemoryUserDefaults()
    }

    func testDocumentedDefaults() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.hotKeyPreset, .none)
        XCTAssertTrue(prefs.sharedBrowserEnabled)
    }

    func testRoundTripPersistence() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.hotKeyPreset = .optionSpace
        prefs.sharedBrowserEnabled = false

        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.hotKeyPreset, .optionSpace)
        XCTAssertFalse(reloaded.sharedBrowserEnabled)
    }

    func testTheLeftColumnStartsOpenAndRemembersBeingCollapsed() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertFalse(prefs.leftColumnCollapsed)
        prefs.leftColumnCollapsed = true
        XCTAssertTrue(AppPreferences(defaults: defaults).leftColumnCollapsed)
    }

    func testEveryPresetHasALabelAndConsistentKeycodes() {
        for preset in AppPreferences.HotKeyPreset.allCases {
            XCTAssertFalse(preset.label.isEmpty)
            if preset == .none {
                XCTAssertNil(preset.keyCode)
                XCTAssertNil(preset.carbonModifiers)
            } else {
                XCTAssertNotNil(preset.keyCode, preset.rawValue)
                XCTAssertNotNil(preset.carbonModifiers, preset.rawValue)
            }
        }
    }

    func testCorruptStoredValueFallsBackToDefault() {
        defaults.set("not-a-preset", forKey: "hotKeyPreset")
        XCTAssertEqual(AppPreferences(defaults: defaults).hotKeyPreset, .none)
    }

    func testAgentModelsDefaultToTheSeededMappingAndPersistEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-prefs-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentModelStore(directory: dir)

        let prefs = AppPreferences(defaults: defaults, modelStore: store)
        XCTAssertEqual(prefs.agentModels.model(for: .codex, tier: .deep), "gpt-6-astra")

        var edited = prefs.agentModels
        edited.setModel("gpt-7-nova", for: .codex, tier: .standard)
        prefs.agentModels = edited

        let reloaded = AppPreferences(defaults: defaults, modelStore: store)
        XCTAssertEqual(reloaded.agentModels.model(for: .codex, tier: .standard), "gpt-7-nova")
    }

    func testAnUnreadableModelsFileSetsARefusalThatClearsOnceItSavesAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-prefs-models-refusal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentModelStore(directory: dir)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: store.path))

        let prefs = AppPreferences(defaults: defaults, modelStore: store)
        XCTAssertNil(prefs.modelsSaveRefusal)

        var edited = prefs.agentModels
        edited.setModel("gpt-7-nova", for: .codex, tier: .standard)
        prefs.agentModels = edited

        let refusal = try XCTUnwrap(prefs.modelsSaveRefusal)
        XCTAssertTrue(refusal.hasPrefix("models.json can't be read:"), refusal)
        XCTAssertTrue(refusal.hasSuffix("Fix or move the file."), refusal)

        try FileManager.default.removeItem(atPath: store.path)
        var editedAgain = prefs.agentModels
        editedAgain.setModel("gpt-7-luna", for: .codex, tier: .light)
        prefs.agentModels = editedAgain

        XCTAssertNil(prefs.modelsSaveRefusal)
    }

    func testAnUnreadableAppsListIsKeptRatherThanLost() {
        let garbage = Data("not json".utf8)
        defaults.set(garbage, forKey: "linkCApps")

        let prefs = AppPreferences(defaults: defaults)

        XCTAssertEqual(prefs.linkCApps, [], "starts empty rather than crashing")
        XCTAssertEqual(defaults.data(forKey: "linkCApps.unreadable"), garbage, "the original bytes are never silently destroyed")
    }

    func testSettingsAppsSurviveAReload() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.linkCApps, [])
        let notes = LinkCAppSetting(folder: "/tools/notes", manifest: LinkCAppManifest(name: "Notes", start: ["uv", "run", "serve", "{port}"], health: "/ok"))
        prefs.linkCApps = [notes]
        XCTAssertEqual(AppPreferences(defaults: defaults).linkCApps, [notes])
    }

    /// Claude Code's terminal already shows the cards through the linkc-agents mod; every other agent's
    /// gets them from linkC.
    func testTheAgentsColumnIsOnForEveryAgentButClaudeCode() {
        let prefs = AppPreferences(defaults: defaults)

        XCTAssertFalse(prefs.showsAgentsColumn(for: .claude))
        for agent in AgentKind.allCases where agent != .claude {
            XCTAssertTrue(prefs.showsAgentsColumn(for: agent), agent.rawValue)
        }
    }

    func testFlippingTheAgentsColumnIsRememberedForThatAgentAlone() {
        let prefs = AppPreferences(defaults: defaults)

        prefs.toggleAgentsColumn(for: .codex)
        prefs.toggleAgentsColumn(for: .claude)

        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertFalse(reloaded.showsAgentsColumn(for: .codex))
        XCTAssertTrue(reloaded.showsAgentsColumn(for: .claude))
        XCTAssertTrue(reloaded.showsAgentsColumn(for: .agy), "another agent keeps its default")

        reloaded.toggleAgentsColumn(for: .codex)
        XCTAssertTrue(AppPreferences(defaults: defaults).showsAgentsColumn(for: .codex))
    }

    func testAnUnreadableAgentsColumnChoiceIsKeptAsideAndTheDefaultsApply() {
        defaults.set("garbage", forKey: "agentsColumn")

        let prefs = AppPreferences(defaults: defaults)

        XCTAssertTrue(prefs.showsAgentsColumn(for: .codex))
        XCTAssertFalse(prefs.showsAgentsColumn(for: .claude))
        XCTAssertEqual(defaults.object(forKey: "agentsColumn.unreadable") as? String, "garbage")
    }
}
