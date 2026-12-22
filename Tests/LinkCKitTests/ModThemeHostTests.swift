import XCTest
@testable import LinkCKit

/// `$.theme.define` in a running host: who may call it, what the host publishes, and what drops a theme.
@MainActor
final class ModThemeHostTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    /// The JavaScript of a palette, on one line so the lines of a mod are the lines a test counts; `focus` is
    /// the color a test changes.
    private func palette(focus: String = "#59c2ff") -> String {
        """
        { background: "#0f1419", raised: "#1a2129", hover: "#212a33", hairline: "#26303a", \
        textPrimary: "#e6e1cf", textSecondary: "#a6a28c", textTertiary: "#5c6773", \
        focus: "\(focus)", attention: "#ff8f40", working: "#e6b450", success: "#aad94c", error: "#f07178" }
        """
    }

    private func define(_ name: String, focus: String = "#59c2ff", glyphs: String = "") -> String {
        "$.theme.define({ name: \"\(name)\", palette: \(palette(focus: focus)),\(glyphs.isEmpty ? "" : " glyphs: \(glyphs),") })"
    }

    @discardableResult
    private func themeMod(_ name: String, themes: [String], permissions: [String] = ["theme"], in directory: URL? = nil) throws -> URL {
        try harness.writeMod(name, in: directory, permissions: permissions, index: """
        export function register($: LinkC): void {
          \(themes.map { define($0) }.joined(separator: "\n  "))
        }
        """)
    }

    // MARK: - Defining

    func testAUserModDefinesATheme() async throws {
        try harness.writeMod("dusk", permissions: ["theme"], index: """
        export function register($: LinkC): void {
          \(define("Solarized dusk", glyphs: #"{ working: "▶", idle: "·", needsYou: "!", shell: ">" }"#))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "dusk")?.state, .on)
        let theme = try XCTUnwrap(host.themes.first)
        XCTAssertEqual(host.themes.count, 1)
        XCTAssertEqual(theme.id, "dusk/Solarized dusk")
        XCTAssertEqual(theme.mod, ModID(scope: .user, name: "dusk"))
        XCTAssertEqual(theme.name, "Solarized dusk")
        XCTAssertEqual(theme.palette.focus, ModColor(r: 0x59, g: 0xc2, b: 0xff))
        XCTAssertEqual(theme.palette.background, ModColor(r: 0x0f, g: 0x14, b: 0x19))
        XCTAssertEqual(theme.glyphs, ModThemeGlyphs(working: "▶", idle: "·", needsYou: "!", shell: ">"))
    }

    func testAModMayDefineSeveralThemes() async throws {
        try themeMod("pair", themes: ["Night", "Day"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["pair/Day", "pair/Night"])
    }

    func testThemesAreSortedByModNameThenThemeName() async throws {
        try themeMod("zeta", themes: ["Alpha"])
        try themeMod("alpha", themes: ["Zulu", "Mike"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["alpha/Mike", "alpha/Zulu", "zeta/Alpha"])
    }

    func testDefiningNeedsThePermission() async throws {
        try themeMod("sneaky", themes: ["Night"], permissions: [])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "sneaky")?.state, .error)
        XCTAssertEqual(status(host, "sneaky")?.lastError, #"mod sneaky: permission "theme" not declared in mod.json (index.ts:2)"#)
        XCTAssertEqual(host.themes, [])
    }

    func testTheSameNameTwiceInOneModIsRefused() async throws {
        try themeMod("twice", themes: ["Night", "Night"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "twice")?.state, .error)
        XCTAssertEqual(status(host, "twice")?.lastError, #"mod twice: theme "Night" is already defined (index.ts:3)"#)
        XCTAssertEqual(host.themes, [], "a mod that failed leaves no themes behind")
    }

    func testAModMayDefineSixteenThemes() async throws {
        try themeMod("many", themes: (1...16).map { "Theme \($0)" })
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "many")?.state, .on)
        XCTAssertEqual(host.themes.count, 16)
    }

    func testASeventeenthThemeIsRefused() async throws {
        try themeMod("many", themes: (1...17).map { "Theme \($0)" })
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "many")?.state, .error)
        XCTAssertEqual(status(host, "many")?.lastError, "mod many: $.theme.define: a mod may define at most 16 themes (index.ts:18)")
        XCTAssertEqual(host.themes, [], "a mod that failed leaves no themes behind")
    }

    func testTwoModsMayUseTheSameThemeName() async throws {
        try themeMod("one", themes: ["Night"])
        try themeMod("two", themes: ["Night"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["one/Night", "two/Night"])
    }

    func testABadSpecTurnsTheModOffAndSaysWhere() async throws {
        try harness.writeMod("typo", permissions: ["theme"], index: """
        export function register($: LinkC): void {
          $.theme.define({ name: "Night", palette: { bg: "#000000" } } as any)
        }
        """)
        try harness.writeMod("short", permissions: ["theme"], index: """
        export function register($: LinkC): void {
          $.theme.define({ name: "Night", palette: { background: "#000" } } as any)
        }
        """)
        try harness.writeMod("nothing", permissions: ["theme"], index: """
        export function register($: LinkC): void {
          ($.theme.define as any)()
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "typo")?.lastError, #"mod typo: $.theme.define: unknown palette key "bg" (index.ts:2)"#)
        XCTAssertEqual(status(host, "short")?.lastError, ##"mod short: $.theme.define: palette is missing "raised" (index.ts:2)"##)
        XCTAssertEqual(status(host, "nothing")?.lastError, "mod nothing: $.theme.define needs an object (index.ts:2)")
        XCTAssertEqual(host.themes, [])
    }

    func testAThemeDefinedByACommandIsPublished() async throws {
        try harness.writeMod("late", permissions: ["theme", "commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run: () => { \(define("Late")) } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes, [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(host.themes.map(\.id), ["late/Late"])
    }

    // MARK: - Repo mods

    func testARepoModThatDeclaresThemeFailsToLoadBeforeTrustIsAsked() async throws {
        try themeMod("paint", themes: ["Night"], in: harness.repoMods(harness.projectA))
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked, [], "the owner is not asked about a mod that cannot load")
        let mod = try XCTUnwrap(status(host, "paint"))
        XCTAssertEqual(mod.state, .error)
        XCTAssertEqual(mod.lastError, #"mod paint: permission "theme" is for user mods only (mod.json)"#)
        XCTAssertEqual(host.themes, [])
    }

    func testARepoModWithoutThemeStillLoads() async throws {
        try themeMod("plain", themes: [], permissions: ["commands"], in: harness.repoMods(harness.projectA))
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host, "plain")?.state, .on)
    }

    // MARK: - Dropping

    func testTurningTheModOffRemovesItsThemesAndOnBringsThemBack() async throws {
        try themeMod("dusk", themes: ["Night"])
        try themeMod("keeper", themes: ["Day"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["dusk/Night", "keeper/Day"])
        let id = ModID(scope: .user, name: "dusk")
        await host.setEnabled(id, false)
        XCTAssertEqual(host.themes.map(\.id), ["keeper/Day"])
        await host.setEnabled(id, true)
        XCTAssertEqual(host.themes.map(\.id), ["dusk/Night", "keeper/Day"])
    }

    func testAModThatFailsLaterTakesItsThemesWithIt() async throws {
        try harness.writeMod("brittle", permissions: ["theme", "commands"], index: """
        export function register($: LinkC): void {
          \(define("Night"))
          $.command.add({ id: "boom", title: "Boom", run: () => { throw new Error("boom") } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["brittle/Night"])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(status(host, "brittle")?.state, .error)
        XCTAssertEqual(host.themes, [])
    }

    func testReloadingPublishesTheNewColors() async throws {
        let folder = try themeMod("dusk", themes: ["Night"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.first?.palette.focus, ModColor(r: 0x59, g: 0xc2, b: 0xff))

        try Data("""
        export function register($: LinkC): void {
          \(define("Night", focus: "#ff00aa"))
        }
        // edited
        """.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(host.themes.map(\.id), ["dusk/Night"])
        XCTAssertEqual(host.themes.first?.palette.focus, ModColor(r: 0xff, g: 0x00, b: 0xaa))
    }

    func testReloadingDropsAThemeTheModNoLongerDefines() async throws {
        let folder = try themeMod("dusk", themes: ["Night", "Day"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.themes.map(\.id), ["dusk/Day", "dusk/Night"])

        try Data("""
        export function register($: LinkC): void {
          \(define("Day"))
        }
        """.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(host.themes.map(\.id), ["dusk/Day"])
    }

    func testRemovingTheModFolderRemovesItsThemes() async throws {
        let folder = try themeMod("dusk", themes: ["Night"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        try FileManager.default.removeItem(at: folder)
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(host.themes, [])
    }

    func testStoppingTheHostRemovesTheThemes() async throws {
        try themeMod("dusk", themes: ["Night"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.stop()
        XCTAssertEqual(host.themes, [])
    }
}
