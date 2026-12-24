import XCTest
@testable import LinkCKit

/// Settings' pages: their order and labels, which one opens first, and which one a
/// "Settings > X" reference in a message points at.
@MainActor
final class SettingsCategoryTests: XCTestCase {

    nonisolated(unsafe) private var defaults: UserDefaults!

    override func setUp() {
        defaults = InMemoryUserDefaults()
    }

    func testTheCategoriesInTheOrderTheSwitcherShowsThem() {
        XCTAssertEqual(SettingsCategory.allCases.map(\.label),
                       ["general", "layout", "providers", "models", "servers", "mods", "apps", "discord"])
    }

    func testSettingsOpensOnGeneralAtFirstAndRemembersTheLastPage() {
        let prefs = AppPreferences(defaults: defaults)
        XCTAssertEqual(prefs.settingsCategory, .general)
        prefs.settingsCategory = .mods
        XCTAssertEqual(AppPreferences(defaults: defaults).settingsCategory, .mods)
    }

    func testAnUnknownStoredPageOpensGeneral() {
        defaults.set("plugins", forKey: "settingsCategory")
        XCTAssertEqual(AppPreferences(defaults: defaults).settingsCategory, .general)
    }

    func testEachPageIsFoundByItsOwnName() {
        for category in SettingsCategory.allCases {
            XCTAssertEqual(SettingsCategory(referenceIn: "Set it in Settings > \(category.label.capitalized)."),
                           category, category.label)
        }
    }

    func testReferencesInTheAppsOwnMessagesFindTheirPage() {
        XCTAssertEqual(SettingsCategory(referenceIn: "Every provider is off. Turn one on in Settings > Providers."),
                       .providers)
        XCTAssertEqual(SettingsCategory(referenceIn:
            "no model configured for kilo tier light — set it in linkC's Settings > Models"), .models)
        XCTAssertEqual(SettingsCategory(referenceIn:
            "turned off: bad data, so no mod runs until they are reset in Settings > Mods"), .mods)
        XCTAssertEqual(SettingsCategory(referenceIn: "The webhook was deleted. Set it again in Settings > Discord."),
                       .discord)
        XCTAssertEqual(SettingsCategory(referenceIn: "Settings > APPS"), .apps)
        XCTAssertEqual(SettingsCategory(referenceIn: "Turn the canvas off in Settings > Layout."), .layout)
    }

    func testWhatMovedIntoGeneralStillFindsGeneral() {
        XCTAssertEqual(SettingsCategory(referenceIn: "A defined theme is listed in Settings > Theme."), .general)
        XCTAssertEqual(SettingsCategory(referenceIn: "the local code graph (Settings > Code graph)"), .general)
        XCTAssertEqual(SettingsCategory(referenceIn: "Settings > Shortcut"), .general)
    }

    func testTextWithoutALinkCSettingsReferenceFindsNothing() {
        XCTAssertNil(SettingsCategory(referenceIn: "Couldn't split: the pane is gone"))
        XCTAssertNil(SettingsCategory(referenceIn: "Settings > Nowhere"))
        XCTAssertNil(SettingsCategory(referenceIn:
            "Turn it on for linkC in System Settings › Privacy & Security › Microphone."))
        XCTAssertNil(SettingsCategory(referenceIn: "Open System Settings > General to change it."))
        XCTAssertNil(SettingsCategory(referenceIn: "Turn it on in Settings > Shared browser."),
                     "the shared browser is added from + now, and has no row in Settings")
    }
}
