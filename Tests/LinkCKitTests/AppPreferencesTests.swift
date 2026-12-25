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
        XCTAssertEqual(prefs.browserRepositories, [])
    }

    func testRoundTripPersistence() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.hotKeyPreset = .optionSpace

        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.hotKeyPreset, .optionSpace)
    }

    /// The Browser flag belongs to a repository root, and is kept until its Browser tab is closed.
    func testTheBrowserFlagIsKeptPerRepository() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.setBrowserAdded(true, repository: "/repo")
        prefs.setBrowserAdded(true, repository: "/other")
        prefs.setBrowserAdded(false, repository: "/other")

        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.browserRepositories, ["/repo"])
        XCTAssertTrue(reloaded.browserAdded(repository: "/repo"))
        XCTAssertFalse(reloaded.browserAdded(repository: "/other"))
    }

    func testTheLeftColumnStartsOpenAndRemembersBeingCollapsed() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertFalse(prefs.leftColumnCollapsed)
        prefs.leftColumnCollapsed = true
        XCTAssertTrue(AppPreferences(defaults: defaults).leftColumnCollapsed)
    }

    func testBoardsStartNotAddedAndAreRememberedPerCanonicalProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-board-pref-\(UUID().uuidString)")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)

        let prefs = AppPreferences(defaults: defaults)
        XCTAssertFalse(prefs.isBoardAdded(to: project.path))
        XCTAssertFalse(prefs.isBoardAdded(to: root.appendingPathComponent("other").path))

        prefs.setBoardAdded(true, to: alias.path)
        XCTAssertTrue(prefs.isBoardAdded(to: project.path + "/"))
        XCTAssertTrue(AppPreferences(defaults: defaults).isBoardAdded(to: alias.path), "it survives a relaunch")

        prefs.setBoardAdded(false, to: project.path)
        XCTAssertFalse(prefs.isBoardAdded(to: alias.path))
        XCTAssertFalse(AppPreferences(defaults: defaults).isBoardAdded(to: project.path))
    }

    func testAnUnreadableBoardProjectListIsKeptAside() {
        defaults.set("not a list", forKey: "boardProjects")

        let prefs = AppPreferences(defaults: defaults)

        XCTAssertFalse(prefs.isBoardAdded(to: "/p/alpha"))
        XCTAssertEqual(defaults.object(forKey: "boardProjects.unreadable") as? String, "not a list")
    }

    func testStoredBoardProjectsAreCanonicalizedAndDeduplicatedAtLoad() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-board-load-\(UUID().uuidString)")
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        defaults.set([alias.path, project.path + "/", alias.path], forKey: "boardProjects")

        let prefs = AppPreferences(defaults: defaults)
        let second = root.appendingPathComponent("second")
        prefs.setBoardAdded(true, to: second.path)

        XCTAssertEqual(defaults.stringArray(forKey: "boardProjects"), [
            ProjectPath.canonical(project.path), ProjectPath.canonical(second.path),
        ])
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

    /// The Code graph row shows what is wrong with the setting as soon as the settings load, and the next save
    /// writes the toggle's value over it.
    func testAValueThatIsNotTrueOrFalseIsShownAtOnceAndReplacedByTheNextSave() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-prefs-code-graph-problem-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AgentModelStore(directory: dir)
        try Data(#"{"models":{"codex":{"standard":"x-standard"}},"codeGraph":"yes"}"#.utf8).write(to: URL(fileURLWithPath: store.path))

        let prefs = AppPreferences(defaults: defaults, modelStore: store)
        XCTAssertEqual(prefs.agentModels.model(for: .codex, tier: .standard), "x-standard", "the tiers survive the bad key")
        XCTAssertFalse(prefs.agentModels.codeGraphEnabled)
        let problem = try XCTUnwrap(prefs.codeGraphProblem, "shown before anything is saved")
        XCTAssertTrue(problem.contains("\"codeGraph\" is \"yes\", not true or false"), problem)
        XCTAssertNil(prefs.modelsSaveRefusal)

        prefs.agentModels.setCodeGraphEnabled(true)
        XCTAssertNil(prefs.modelsSaveRefusal, "the save was not refused")
        XCTAssertNil(prefs.codeGraphProblem, "the value is replaced, so there is nothing left to show")
        XCTAssertTrue(store.load().codeGraphEnabled)
        XCTAssertNil(store.loaded().codeGraphProblem)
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

    func testTheInspectorStartsOnAndRemembersBeingHidden() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertTrue(prefs.showsInspector)
        prefs.showsInspector = false
        XCTAssertFalse(AppPreferences(defaults: defaults).showsInspector)
    }

    func testNoThemeIsChosenAtFirstAndTheChoiceIsRemembered() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertNil(prefs.selectedTheme)
        prefs.selectedTheme = "dusk/Solarized dusk"
        XCTAssertEqual(AppPreferences(defaults: defaults).selectedTheme, "dusk/Solarized dusk")
    }

    func testChoosingTheBuiltInThemeForgetsTheSavedOne() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.selectedTheme = "dusk/Night"
        prefs.selectedTheme = nil
        XCTAssertNil(AppPreferences(defaults: defaults).selectedTheme)
        XCTAssertNil(defaults.object(forKey: "selectedTheme"))
    }

    // MARK: - Layout

    func testTheLayoutStartsWithTheInspectorOnTheLeftAndTheCanvasOn() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.inspectorSide, .left)
        XCTAssertTrue(prefs.showsCanvas)
        XCTAssertEqual(prefs.canvasWidth, ShellLayout.defaultCanvasWidth)
        XCTAssertEqual(prefs.leftWidth, ShellLayout.defaultLeftWidth)
        XCTAssertEqual(prefs.leftSectionOrder, [])
    }

    func testTheLeftColumnStartsWithTheSessionAndRepoSectionsHidden() {
        XCTAssertEqual(AppPreferences(defaults: defaults).hiddenLeftSections, ["session", "repo"])
        XCTAssertNil(defaults.object(forKey: "hiddenLeftSections"), "reading the default saves nothing")
    }

    func testShowingASectionThatStartsHiddenIsRemembered() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.setLeftSection(.session, hidden: false)
        XCTAssertEqual(AppPreferences(defaults: defaults).hiddenLeftSections, ["repo"])
        prefs.setLeftSection(.repo, hidden: false)
        XCTAssertEqual(AppPreferences(defaults: defaults).hiddenLeftSections, [],
                       "a saved empty list stays empty: the sections the user showed do not hide again")
    }

    func testTheLayoutIsRemembered() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.inspectorSide = .right
        prefs.showsCanvas = false
        prefs.canvasWidth = 312
        prefs.leftWidth = 300
        prefs.leftSectionOrder = ["repo", "tree"]
        prefs.hiddenLeftSections = ["usage"]
        let reloaded = AppPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.inspectorSide, .right)
        XCTAssertFalse(reloaded.showsCanvas)
        XCTAssertEqual(reloaded.canvasWidth, 312)
        XCTAssertEqual(reloaded.leftWidth, 300)
        XCTAssertEqual(reloaded.leftSectionOrder, ["repo", "tree"])
        XCTAssertEqual(reloaded.hiddenLeftSections, ["usage"])
    }

    func testTheSystemBarStartsOnAndTheChoiceIsKept() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertTrue(prefs.showsSystemBar)
        XCTAssertNil(defaults.object(forKey: "showsSystemBar"), "reading the default saves nothing")
        prefs.showsSystemBar = false
        XCTAssertFalse(AppPreferences(defaults: defaults).showsSystemBar)
        prefs.showsSystemBar = true
        XCTAssertTrue(AppPreferences(defaults: defaults).showsSystemBar)
    }

    func testToolServersStartOnFirstUseUntilTheUserSaysOtherwise() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertTrue(prefs.startsToolServersOnFirstUse, "a copy of every server in every session takes gigabytes")
        prefs.startsToolServersOnFirstUse = false
        XCTAssertFalse(AppPreferences(defaults: defaults).startsToolServersOnFirstUse)
    }

    func testEveryToolServerIsOnUntilItIsSwitchedOff() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertTrue(prefs.switchedOffToolServers.isEmpty)
        prefs.switchedOffToolServers = ["sums", "maps"]
        XCTAssertEqual(AppPreferences(defaults: defaults).switchedOffToolServers, ["sums", "maps"])
        prefs.switchedOffToolServers.remove("sums")
        XCTAssertEqual(AppPreferences(defaults: defaults).switchedOffToolServers, ["maps"])
    }

    func testAnUnknownStoredSideStartsOnTheLeft() {
        defaults.set("middle", forKey: "inspectorSide")
        XCTAssertEqual(AppPreferences(defaults: defaults).inspectorSide, .left)
    }

    func testHidingASectionTogglesItsKey() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.hiddenLeftSections = []
        prefs.setLeftSection(.usage, hidden: true)
        prefs.setLeftSection(.repo, hidden: true)
        prefs.setLeftSection(.usage, hidden: true)
        XCTAssertEqual(prefs.hiddenLeftSections, ["usage", "repo"])
        prefs.setLeftSection(.usage, hidden: false)
        XCTAssertEqual(prefs.hiddenLeftSections, ["repo"])
    }

    func testMovingASectionSavesTheWholeOrder() {
        let prefs = AppPreferences(defaults: defaults)
        prefs.moveLeftSection(.usage, by: -1, among: [.tree, .session, .usage])
        XCTAssertEqual(AppPreferences(defaults: defaults).leftSectionOrder, ["tree", "usage", "session"])
    }
}
