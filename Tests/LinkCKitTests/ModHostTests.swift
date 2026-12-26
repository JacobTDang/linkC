import Observation
import XCTest
@testable import LinkCKit

/// The mod runtime end to end: folders on disk in, toasts, commands and states out.
@MainActor
final class ModHostTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String, in scope: ModScope = .user, file: StaticString = #filePath, line: UInt = #line) -> ModStatus? {
        let found = host.mods.first { $0.id == ModID(scope: scope, name: name) }
        XCTAssertNotNil(found, "no mod \(name) in \(host.mods.map(\.id.id))", file: file, line: line)
        return found
    }

    private func event(_ name: ModEventName, project: String?, _ payload: [String: JSONValue] = [:]) -> ModEvent {
        ModEvent(name: name, project: project, payload: .object(payload))
    }

    func testWebTabUsesSnapshotAndIsRemovedOnReloadAndDisable() async throws {
        let folder = try harness.writeMod("web-example", permissions: ["web"], index: "export function register($) {}",
                                          files: ["web/index.html": "first"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let first = try XCTUnwrap(host.surfaces(.tab, project: nil).first?.web)
        XCTAssertEqual(first.files["web/index.html"], Data("first".utf8))
        try Data("second".utf8).write(to: folder.appendingPathComponent("web/index.html"))
        XCTAssertEqual(first.files["web/index.html"], Data("first".utf8))
        await host.rescan()
        let second = try XCTUnwrap(host.surfaces(.tab, project: nil).first?.web)
        XCTAssertEqual(second.files["web/index.html"], Data("second".utf8))
        XCTAssertNotEqual(first.generation, second.generation)
        await host.setEnabled(ModID(scope: .user, name: "web-example"), false)
        XCTAssertTrue(host.surfaces(.tab, project: nil).isEmpty)
    }

    func testWebTabReceivesPublishedData() async throws {
        try harness.writeMod("web-data", permissions: ["web"], index: #"export function register($) { $.web.publish({ message: "ready" }) }"#,
                             files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let web = try XCTUnwrap(host.surfaces(.tab, project: nil).first?.web)
        XCTAssertEqual(web.page.json, #"{"message":"ready"}"#)
    }

    /// The canvas shows the mod's page beside its tab. Each is a page of its own, and both get what the mod publishes.
    func testTheCanvasShowsTheModsPage() async throws {
        let source = """
        export function register($) {
          $.canvas.web("Runs")
          $.web.publish({ count: 1 })
          $.events.on("session.started", () => $.web.publish({ count: 2 }))
        }
        """
        try harness.writeMod("web-canvas", permissions: ["web", "canvas", "events"], index: source, files: ["web/index.html": "page"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let section = try XCTUnwrap(host.surfaces(.canvas, project: nil).first)
        let tab = try XCTUnwrap(host.surfaces(.tab, project: nil).first)
        let page = try XCTUnwrap(section.web)
        XCTAssertEqual(section.title, "Runs")
        XCTAssertEqual(page.files["web/index.html"], Data("page".utf8))
        XCTAssertNotEqual(page.generation, tab.web?.generation, "one loaded page can't be in two places")
        XCTAssertNotEqual(section.id, tab.id)
        XCTAssertEqual(page.page.json, #"{"count":1}"#)
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(page.page.json, #"{"count":2}"#)
        XCTAssertEqual(tab.web?.page.json, #"{"count":2}"#)
        await host.setEnabled(ModID(scope: .user, name: "web-canvas"), false)
        XCTAssertTrue(host.surfaces.isEmpty)
    }

    func testTheCanvasCanShowThePageLater() async throws {
        let source = """
        export function register($) {
          $.web.publish({ count: 1 })
          $.events.on("session.started", () => $.canvas.web("Runs"))
        }
        """
        try harness.writeMod("web-later", permissions: ["web", "canvas", "events"], index: source, files: ["web/index.html": "page"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertTrue(host.surfaces(.canvas, project: nil).isEmpty)
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(host.surfaces(.canvas, project: nil).first?.web?.page.json, #"{"count":1}"#)
    }

    func testTheCanvasPageNeedsBothPermissionsATitleAndIsShownOnce() async throws {
        let calls: [(name: String, permissions: [String], call: String, error: String)] = [
            ("no-canvas", ["web"], #"$.canvas.web("Runs")"#, #"permission "canvas" not declared in mod.json"#),
            ("no-web", ["canvas"], #"$.canvas.web("Runs")"#, #"permission "web" not declared in mod.json"#),
            ("no-title", ["canvas", "web"], "$.canvas.web()", "$.canvas.web needs a title"),
            ("twice", ["canvas", "web"], #"$.canvas.web("A"); $.canvas.web("B")"#, "the canvas already shows this mod's page"),
        ]
        for one in calls {
            try harness.writeMod(one.name, permissions: one.permissions, index: "export function register($) { \(one.call) }",
                                 files: ["web/index.html": "page"])
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for one in calls {
            XCTAssertTrue(status(host, one.name)?.lastError?.contains(one.error) == true,
                          "\(one.name): \(status(host, one.name)?.lastError ?? "no error")")
        }
    }

    func testAModDrawsALineInTheTopBar() async throws {
        let source = """
        export function register($) {
          let jobs = 1
          $.bar.top("box", () => [$.ui.Text({ text: `${jobs} jobs` })])
          $.bar.widget("box", () => [$.ui.Text({ text: "below" })])
          $.events.on("session.started", () => { jobs = 2; $.ui.refresh() })
        }
        """
        try harness.writeMod("top-line", permissions: ["bar", "events"], index: source)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let top = try XCTUnwrap(host.surfaces(.topBar, project: "/any/project").first)
        XCTAssertEqual(host.surfaces(.bar, project: nil).count, 1, "the bottom bar's line is its own")
        XCTAssertNotEqual(host.surfaces(.bar, project: nil).first?.id, top.id)
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertNotEqual(host.surfaces(.topBar, project: nil).first?.elements, top.elements)
    }

    func testTheTopBarTakesOneLineAndNeedsThePermission() async throws {
        let calls: [(name: String, permissions: [String], call: String, error: String)] = [
            ("top-no-bar", [], #"$.bar.top("a", () => [])"#, #"permission "bar" not declared in mod.json"#),
            ("top-no-id", ["bar"], "$.bar.top()", "$.bar.top needs an id"),
            ("top-divider", ["bar"], #"$.bar.top("a", () => [$.ui.Divider({})])"#, "a bar widget is one line"),
        ]
        for one in calls {
            try harness.writeMod(one.name, permissions: one.permissions, index: "export function register($) { \(one.call) }")
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for one in calls {
            XCTAssertTrue(status(host, one.name)?.lastError?.contains(one.error) == true,
                          "\(one.name): \(status(host, one.name)?.lastError ?? "no error")")
        }
    }

    /// A mod with a line in the top bar is opened from there: its tab is in the strip only while it is open.
    func testTheTabOfAModInTheTopBarIsListedOnlyWhileOpen() async throws {
        let line = #"$.bar.top("box", () => [$.ui.Text({ text: "1 job" })])"#
        try harness.writeMod("lined", permissions: ["bar", "web"], index: "export function register($) { \(line) }", files: ["web/index.html": "page"])
        try harness.writeMod("plain", permissions: ["web"], index: "export function register($) {}", files: ["web/index.html": "page"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let tabs = host.surfaces(.tab, project: nil)
        let lined = try XCTUnwrap(tabs.first { $0.mod.name == "lined" }), plain = try XCTUnwrap(tabs.first { $0.mod.name == "plain" })
        XCTAssertEqual(host.listedTabs(project: nil, open: []).map(\.id), [plain.id])
        XCTAssertEqual(host.listedTabs(project: nil, open: [lined.id]).map(\.id), tabs.map(\.id))
        let top = try XCTUnwrap(host.surfaces(.topBar, project: nil).first)
        XCTAssertEqual(host.tab(besideLine: top, project: nil)?.id, lined.id)
    }

    /// Reading every mod's folder is disk work, done again at each change in one: no window waits for it.
    func testTheFoldersAreReadOffTheMainThread() async throws {
        try harness.writeMod("one", index: "export function register($) {}")
        let threads = Threads()
        let host = try harness.makeHost(configure: { configuration in
            configuration.discover = { threads.note(); return ModLoader.discover(userMods: $0, projects: $1) }
        })
        await host.start(projects: [])
        XCTAssertEqual(host.mods.map(\.id.name), ["one"])
        XCTAssertEqual(threads.onMain, [false])
    }

    func testAHostStoppedWhileItReadsTheFoldersLoadsNothing() async throws {
        try harness.writeMod("one", index: "export function register($) {}")
        let reading = expectation(description: "the folders are being read"), goOn = DispatchSemaphore(value: 0)
        let host = try harness.makeHost(configure: { configuration in
            configuration.discover = { reading.fulfill(); goOn.wait(); return ModLoader.discover(userMods: $0, projects: $1) }
        })
        let start = Task { await host.start(projects: []) }
        await fulfillment(of: [reading], timeout: 5)
        host.stop()
        goOn.signal()
        await start.value
        XCTAssertEqual(host.mods.count, 0)
    }

    func testAnInspectorSectionWithNothingInItTakesNoRoom() async throws {
        let source = """
        export function register($) {
          $.inspector.section("empty", "Test box", () => [])
          $.inspector.section("full", "Jobs", () => [$.ui.Text({ text: "one" })])
        }
        """
        try harness.writeMod("test-box", permissions: ["inspector"], index: source)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.surfaces(.inspector, project: nil).map(\.qualifier), [nil, "test-box"], "a title that is the mod's name says it once")
        XCTAssertEqual(host.inspectorSections(project: nil).map(\.title), ["Jobs"])
    }

    /// A publish reaches the mod's own page and nothing else: whatever draws the list of surfaces (the tab strip,
    /// the inspector, the canvas) is not told to draw again.
    func testAPublishChangesOnlyItsPage() async throws {
        let source = """
        export function register($) {
          $.web.publish({ count: 1 })
          $.events.on("session.started", () => $.web.publish({ count: 2 }))
        }
        """
        try harness.writeMod("web-live", permissions: ["web", "events"], index: source, files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let page = try XCTUnwrap(host.surfaces(.tab, project: nil).first?.web?.page)
        let list = Changes(), own = Changes()
        withObservationTracking { _ = host.surfaces } onChange: { list.add() }
        withObservationTracking { _ = page.json } onChange: { own.add() }
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(page.json, #"{"count":2}"#)
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(list.count, 0, "a publish must not redraw what lists the surfaces")

        withObservationTracking { _ = page.json } onChange: { own.add() }
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(own.count, 1, "the same value again is not a change")
    }

    private final class Threads: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Bool] = []
        var onMain: [Bool] { lock.withLock { seen } }
        func note() { let main = Thread.isMainThread; lock.withLock { seen.append(main) } }
    }

    private final class Changes: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    /// The page is sent each value once: a view update that brings nothing new sends nothing, and a page that
    /// loads again gets the newest value again.
    func testAPageIsSentEachValueOnce() {
        let page = ModWebPage(json: nil, media: [:])
        var delivery = ModWebDelivery()
        XCTAssertNil(delivery.next(of: page), "the page has not loaded")
        delivery.loaded()
        XCTAssertNil(delivery.next(of: page), "nothing is published")
        page.publish("1")
        XCTAssertEqual(delivery.next(of: page), "1")
        XCTAssertNil(delivery.next(of: page))
        page.publish("1")
        XCTAssertNil(delivery.next(of: page))
        page.publish("2")
        XCTAssertEqual(delivery.next(of: page), "2")
        delivery.loading()
        XCTAssertNil(delivery.next(of: page))
        delivery.loaded()
        XCTAssertEqual(delivery.next(of: page), "2")
    }

    func testAPublishedValueMustBeJSON() async throws {
        try harness.writeMod("web-function", permissions: ["web"], index: "export function register($) { $.web.publish(() => 1) }",
                             files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertTrue(status(host, "web-function")?.lastError?.contains("the value is not JSON") == true)
    }

    func testWebDataUpdatesStayInTheirOwnTab() async throws {
        let source = """
        export function register($) {
          $.web.publish({ count: 1 })
          $.events.on("session.started", () => $.web.publish({ count: 2 }))
        }
        """
        try harness.writeMod("web-live", permissions: ["web", "events"], index: source,
                             files: ["web/index.html": "<html></html>"])
        try harness.writeMod("web-other", permissions: ["web"], index: #"export function register($) { $.web.publish({ count: 9 }) }"#,
                             files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        let before = try XCTUnwrap(host.surfaces(.tab, project: nil).first { $0.mod.name == "web-live" }?.web)
        await host.deliver(event(.sessionStarted, project: nil))
        let tabs = host.surfaces(.tab, project: nil)
        let after = try XCTUnwrap(tabs.first { $0.mod.name == "web-live" }?.web)
        XCTAssertEqual(after.page.json, #"{"count":2}"#)
        XCTAssertEqual(after.generation, before.generation)
        XCTAssertEqual(tabs.first { $0.mod.name == "web-other" }?.web?.page.json, #"{"count":9}"#)
    }

    func testWebDataRequiresPermissionAndRejectsOversize() async throws {
        try harness.writeMod("web-no-permission", index: #"export function register($) { $.web.publish({}) }"#)
        try harness.writeMod("web-too-large", permissions: ["web"],
                             index: #"export function register($) { $.web.publish("x".repeat(530000)) }"#,
                             files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertTrue(status(host, "web-no-permission")?.lastError?.contains("permission \"web\" not declared") == true)
        XCTAssertTrue(status(host, "web-too-large")?.lastError?.contains("data exceeds 512 KB") == true)
        XCTAssertTrue(host.surfaces(.tab, project: nil).isEmpty)
    }

    func testWebMediaRegistersOnlyForItsOwnTab() async throws {
        let movie = URL(fileURLWithPath: harness.projectA).appendingPathComponent("draft.mp4")
        try Data([0, 0, 0, 16] + Array("ftypisom".utf8) + [0, 0, 0, 0]).write(to: movie)
        let source = #"export function register($) { $.web.publish({ url: $.web.media("draft.mp4") }) }"#
        for name in ["media-a", "media-b"] {
            try harness.writeMod(name, in: harness.repoMods(harness.projectA), permissions: ["web", "fs:read"],
                                 index: source, files: ["web/index.html": "<html></html>"])
        }
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let tabs = host.surfaces(.tab, project: harness.projectA)
        let a = try XCTUnwrap(tabs.first { $0.mod.name == "media-a" }?.web)
        let b = try XCTUnwrap(tabs.first { $0.mod.name == "media-b" }?.web)
        guard case let .object(aData) = a.published, case let .string(aURL) = aData["url"],
              case let .object(bData) = b.published, case let .string(bURL) = bData["url"] else {
            return XCTFail("each tab must receive a media URL")
        }
        XCTAssertTrue(aURL.hasPrefix("media/"), aURL)
        XCTAssertFalse(aURL.contains("draft.mp4"), "URLs must not expose local paths")
        XCTAssertNotEqual(aURL, bURL, "media URLs must be scoped to their own mod generation")
    }

    func testWebMediaThePageShowsOutlivesAFullWindowOfNewerFiles() async throws {
        let project = URL(fileURLWithPath: harness.projectA)
        let movie = Data([0, 0, 0, 16] + Array("ftypisom".utf8) + [0, 0, 0, 0])
        try movie.write(to: project.appendingPathComponent("playing.mp4"))
        for i in 0...2000 { try movie.write(to: project.appendingPathComponent("\(i).mp4")) }
        // Each run asks for the next 500 files, so that no one call runs into the time limit.
        let source = """
        export function register($) {
          let next = 0
          $.web.publish({ url: $.web.media("playing.mp4") })
          $.command.add({ id: "more", title: "More", run() {
            for (let n = 0; n < 500 && next <= 2000; n++) $.web.media(next++ + ".mp4")
          } })
        }
        """
        try harness.writeMod("window", in: harness.repoMods(harness.projectA), permissions: ["web", "fs:read", "commands"],
                             index: source, files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let more = try XCTUnwrap(host.commands(for: harness.projectA).first)
        for _ in 0..<5 { host.run(more) }
        await host.idle()
        let tab = try XCTUnwrap(host.surfaces(.tab, project: harness.projectA).first { $0.mod.name == "window" }?.web)
        guard case let .object(data) = tab.published, case let .string(url) = data["url"] else {
            return XCTFail("the tab must receive a media URL")
        }
        XCTAssertNotNil(tab.page.media[String(url.dropFirst("media/".count))], "what the page shows must not die")
        XCTAssertEqual(tab.page.media.count, 2001, "the oldest unnamed file must have been let go")
    }

    func testWebMediaAcceptsAgentAudio() async throws {
        let project = URL(fileURLWithPath: harness.projectA)
        try Data("ID3\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}".utf8).write(to: project.appendingPathComponent("take.mp3"))
        try harness.writeMod("audio", in: harness.repoMods(harness.projectA), permissions: ["web", "fs:read"],
                             index: #"export function register($) { $.web.publish({ url: $.web.media("take.mp3") }) }"#, files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let tab = try XCTUnwrap(host.surfaces(.tab, project: harness.projectA).first { $0.mod.name == "audio" }?.web)
        XCTAssertEqual(tab.page.media.values.first?.mime, "audio/mpeg")
    }

    func testWebMediaRejectsEscapesAndRequiresBothPermissions() async throws {
        let project = URL(fileURLWithPath: harness.projectA)
        let outside = harness.root.appendingPathComponent("outside.mp4")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link.mp4"), withDestinationURL: outside)
        try Data([0, 0, 0, 16] + Array("ftypisom".utf8) + [0, 0, 0, 0]).write(to: project.appendingPathComponent("inside.mp4"))
        let cases: [(String, String, [String], String)] = [
            ("traversal", "../outside.mp4", ["web", "fs:read"], "outside"),
            ("absolute", outside.path, ["web", "fs:read"], "outside"),
            ("symlink", "link.mp4", ["web", "fs:read"], "outside"),
            ("missing", "missing.mp4", ["web", "fs:read"], "missing"),
            ("directory", ".", ["web", "fs:read"], "regular file"),
            ("no-fs", "inside.mp4", ["web"], "permission \"fs:read\""),
            ("no-web", "inside.mp4", ["fs:read"], "permission \"web\""),
        ]
        for (name, path, permissions, _) in cases {
            let argument = String(data: try JSONEncoder().encode(path), encoding: .utf8)!
            try harness.writeMod(name, in: harness.repoMods(harness.projectA), permissions: permissions,
                                 index: "export function register($) { $.web.media(\(argument)) }",
                                 files: ["web/index.html": "<html></html>"])
        }
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        for (name, _, _, expected) in cases {
            let mod = try XCTUnwrap(status(host, name, in: .repo(project: harness.projectA)))
            XCTAssertEqual(mod.state, .error, "\(name) must be refused")
            XCTAssertTrue(mod.lastError?.localizedCaseInsensitiveContains(expected) == true, "\(name): \(mod.lastError ?? "no error")")
        }
    }

    // MARK: - Loading

    func testAModLoadsAndRegisters() async throws {
        try harness.writeMod("hello", index: #"export function register($) { $.toast("hello from register") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "hello")?.state, .on)
        XCTAssertEqual(harness.said, ["hello from register"])
    }

    func testTypeScriptWithTypesInterfacesAndGenericsRuns() async throws {
        try harness.writeMod("typed", index: """
        interface Box<T> { value: T }
        type Pair<A, B> = [A, B]
        function wrap<T>(value: T): Box<T> { return { value } }
        export function register($: LinkC): void {
          const box: Box<number> = wrap<number>(41)
          const pair: Pair<string, number> = ["answer", box.value + 1]
          $.toast(`${pair[0]}=${pair[1]}`)
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, ["answer=42"])
        XCTAssertEqual(status(host, "typed")?.state, .on)
    }

    func testRelativeImportsInsideTheModWork() async throws {
        try harness.writeMod("multi", index: """
        import { greet } from "./lib/greet"
        import { shout } from "./lib/shout.ts"
        export function register($: LinkC): void { $.toast(shout(greet("world"))) }
        """, files: [
            "lib/greet.ts": #"export function greet(name: string): string { return "hello " + name }"#,
            "lib/shout.ts": #"import { greet } from "./greet"; export const shout = (s: string): string => s.toUpperCase() + (greet === undefined ? "?" : "!")"#,
        ])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "multi")?.state, .on, status(host, "multi")?.lastError ?? "")
        XCTAssertEqual(harness.said, ["HELLO WORLD!"])
    }

    func testImportsOutsideTheModAreRefusedAtLoad() async throws {
        try Data("export const x = 1".utf8).write(to: harness.userMods.appendingPathComponent("outside.ts"))
        let cases: [(name: String, spec: String)] = [
            ("up", "../outside"), ("absolute", "/etc/hosts"), ("bare", "lodash"), ("node", "node:fs"), ("json", "./data.json"),
        ]
        for (name, spec) in cases {
            try harness.writeMod(name, index: """
            import * as other from "\(spec)"
            export function register($: LinkC): void { $.toast(String(other)) }
            """, files: ["data.json": "{}"])
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, spec) in cases {
            let status = try XCTUnwrap(status(host, name))
            XCTAssertEqual(status.state, .error, spec)
            XCTAssertTrue(status.lastError?.hasPrefix(#"mod \#(name): import "\#(spec)" refused"#) == true, "\(spec): \(status.lastError ?? "")")
            XCTAssertTrue(status.lastError?.hasSuffix("(index.ts:1)") == true, "\(spec): \(status.lastError ?? "")")
        }
        XCTAssertEqual(harness.toasts.count, cases.count, "each refusal is a toast, and nothing else toasted")
    }

    func testALinkOutOfTheFolderFailsTheModBeforeAnyOfItRuns() async throws {
        let outside = harness.root.appendingPathComponent("elsewhere.ts")
        try Data("export const x = 1".utf8).write(to: outside)
        let folder = try harness.writeMod("linked", index: """
        import { x } from "./sneaky"
        export function register($: LinkC): void { $.toast(String(x)) }
        """)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("sneaky.ts"), withDestinationURL: outside)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "linked")?.state, .error)
        XCTAssertEqual(status(host, "linked")?.lastError, "mod linked: sneaky.ts is outside the mod folder (it is a link to somewhere else) (sneaky.ts)")
        XCTAssertEqual(harness.said, [])
    }

    func testAMissingImportIsNamed() async throws {
        try harness.writeMod("gone", index: """
        import { nothing } from "./nowhere"
        export function register($: LinkC): void { $.toast(String(nothing)) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertTrue(status(host, "gone")?.lastError?.contains(#"cannot find "./nowhere""#) == true, status(host, "gone")?.lastError ?? "")
    }

    func testASyntaxErrorTurnsTheModOffWithFileAndLine() async throws {
        try harness.writeMod("broken", index: "const a = 1\nexport function register($ {\n}\n")
        let host = try harness.makeHost()
        await host.start(projects: [])
        let status = try XCTUnwrap(status(host, "broken"))
        XCTAssertEqual(status.state, .error)
        XCTAssertTrue(status.lastError?.hasPrefix("mod broken: ") == true && status.lastError?.hasSuffix("(index.ts:2)") == true, status.lastError ?? "")
    }

    func testAModWithoutRegisterIsRefused() async throws {
        try harness.writeMod("inert", index: "export const nothing = 1")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "inert")?.lastError, "mod inert: index.ts must export a function named register (index.ts)")
    }

    func testAnInvalidManifestIsAnErrorInTheList() async throws {
        try harness.writeMod("bad-perm", permissions: ["tab", "network"], index: "export function register($) {}")
        try harness.writeMod("no-version", manifest: #"{ "name": "no-version" }"#, index: "export function register($) {}")
        try harness.writeMod("Wrong_Name", manifest: #"{ "name": "Wrong_Name", "version": "1" }"#, index: "export function register($) {}")
        let folder = harness.userMods.appendingPathComponent("no-manifest")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "bad-perm")?.lastError, #"mod bad-perm: unknown permission "network" (mod.json)"#)
        XCTAssertEqual(status(host, "no-version")?.lastError, #"mod no-version: missing "version" (mod.json)"#)
        XCTAssertEqual(status(host, "Wrong_Name")?.state, .error)
        XCTAssertEqual(status(host, "no-manifest")?.lastError, "mod no-manifest: mod.json not found (mod.json)")
        for name in ["bad-perm", "no-version", "Wrong_Name", "no-manifest"] { XCTAssertEqual(status(host, name)?.state, .error) }
        XCTAssertEqual(harness.toasts.count, 4)
    }

    func testClaudeCodeModsInTheSameFolderAreNotLinkCMods() async throws {
        let plugin = harness.userMods.appendingPathComponent("inline-images/.claude-plugin")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: plugin.appendingPathComponent("plugin.json"))
        try FileManager.default.createDirectory(at: harness.userMods.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: harness.userMods.appendingPathComponent("notes.txt"))
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.mods, [])
        XCTAssertEqual(harness.toasts.count, 0)
    }

    // MARK: - Permissions

    func testEveryCallNeedingAPermissionNamesItWhenItIsMissing() async throws {
        try harness.writeMod("no-events", index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => {})
        }
        """)
        try harness.writeMod("no-commands", index: """
        export function register($: LinkC): void {

          $.command.add({ id: "x", title: "X", run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "no-events")?.lastError, #"mod no-events: permission "events" not declared in mod.json (index.ts:2)"#)
        XCTAssertEqual(status(host, "no-commands")?.lastError, #"mod no-commands: permission "commands" not declared in mod.json (index.ts:3)"#)
        XCTAssertEqual(harness.toastTexts, [
            #"mod no-commands: permission "commands" not declared in mod.json (index.ts:3)"#,
            #"mod no-events: permission "events" not declared in mod.json (index.ts:2)"#,
        ], "mods load in name order")
    }

    func testToastAndStoreNeedNoPermission() async throws {
        try harness.writeMod("free", index: """
        export function register($: LinkC): void { $.store.set("k", 1); $.toast("ok " + $.store.get("k")) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, ["ok 1"])
    }

    func testBadArgumentsAreErrorsNotSilence() async throws {
        let calls = [
            ("event", #"$.events.on("session.nope", () => {})"#, #"unknown event "session.nope""#),
            ("handler", #"$.events.on("session.started", 5)"#, "$.events.on needs a function"),
            ("tone", #"$.toast("x", "purple")"#, #"unknown tone "purple""#),
            ("text", "$.toast(5)", "$.toast needs a text string"),
            ("circular", #"const a: any = {}; a.a = a; $.store.set("k", a)"#, "$.store.set: the value is not JSON"),
            ("undefined", #"$.store.set("k", undefined)"#, "$.store.set: the value is not JSON"),
            ("key", "$.store.get(5)", "$.store.get needs a string key"),
        ]
        for (name, call, _) in calls {
            try harness.writeMod(name, permissions: ["events"], index: "export function register($: LinkC): void {\n  \(call)\n}")
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, expected) in calls {
            let error = status(host, name)?.lastError ?? ""
            XCTAssertTrue(error.hasPrefix("mod \(name): \(expected)") && error.hasSuffix("(index.ts:2)"), "\(name): \(error)")
        }
    }

    // MARK: - Failing loud

    func testAThrowInRegisterTurnsTheModOffAndSaysWhere() async throws {
        try harness.writeMod("thrower", index: """
        export function register($: LinkC): void {
          $.toast("before")
          throw new Error("kaput")
        }
        """)
        try harness.writeMod("fine", index: "export function register($) { $.toast('fine') }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "thrower")?.state, .error)
        XCTAssertEqual(status(host, "thrower")?.lastError, "mod thrower: kaput (index.ts:3)")
        XCTAssertEqual(status(host, "fine")?.state, .on)
        XCTAssertTrue(harness.toasts.contains { $0.text == "mod thrower: kaput (index.ts:3)" && $0.tone == .error })
    }

    func testAThrowInACallbackTurnsTheModOffAndItHearsNothingMore() async throws {
        try harness.writeMod("fragile", permissions: ["events", "commands"], index: """
        export function register($: LinkC): void {
          let n = 0
          $.events.on("session.started", () => {
            n += 1
            $.toast("heard " + n)
            if (n === 2) throw new TypeError("second one hurts")
          })
          $.command.add({ id: "go", title: "Go", run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.commands(for: nil).map(\.id), ["go"])

        await host.deliver(event(.sessionStarted, project: nil))
        await host.deliver(event(.sessionStarted, project: nil))
        await host.deliver(event(.sessionStarted, project: nil))

        XCTAssertEqual(harness.toastTexts, ["mod fragile: heard 1", "mod fragile: heard 2", "mod fragile: second one hurts (index.ts:6)"])
        XCTAssertEqual(status(host, "fragile")?.state, .error)
        XCTAssertEqual(host.commands(for: nil), [], "a mod that is off has no commands")
    }

    func testTheTimeLimitCutsOffARunawayCallback() async throws {
        try harness.writeMod("spinner", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => { while (true) {} })
        }
        """)
        try harness.writeMod("bystander", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.started", () => $.toast("still here")) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let started = Date()
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)

        XCTAssertEqual(status(host, "spinner")?.state, .error)
        XCTAssertEqual(status(host, "spinner")?.lastError, "mod spinner: ran longer than 250 ms and was stopped (index.ts:2)")
        XCTAssertEqual(status(host, "bystander")?.state, .on)
        XCTAssertEqual(harness.toastTexts.filter { $0.contains("spinner") }.count, 1)
        XCTAssertTrue(harness.said.contains("still here"), "the next mod still got the event: \(harness.toastTexts)")
    }

    func testARunawayRegisterIsCutOffToo() async throws {
        try harness.writeMod("endless", index: "export function register($: LinkC): void { for (;;) {} }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "endless")?.state, .error)
        XCTAssertEqual(status(host, "endless")?.lastError, "mod endless: ran longer than 250 ms and was stopped (index.ts:1)")
    }

    // MARK: - Events

    func testAUserModHearsEveryProjectAndARepoModOnlyItsOwn() async throws {
        let listen = """
        export function register($: LinkC): void {
          $.events.on("session.started", (s: { project: string; id: string }) => $.toast(NAME + " " + s.id + " " + s.project.split("/").pop()))
        }
        """
        try harness.writeMod("everywhere", permissions: ["events"], index: listen.replacingOccurrences(of: "NAME", with: #""user""#))
        try harness.writeMod("only-a", in: harness.repoMods(harness.projectA), permissions: ["events"],
                             index: listen.replacingOccurrences(of: "NAME", with: #""repoA""#))
        try harness.writeMod("only-b", in: harness.repoMods(harness.projectB), permissions: ["events"],
                             index: listen.replacingOccurrences(of: "NAME", with: #""repoB""#))
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])

        await host.deliver(event(.sessionStarted, project: harness.projectA, ["id": .string("1"), "project": .string(harness.projectA)]))
        XCTAssertEqual(harness.said.sorted(), ["repoA 1 roblox-automation", "user 1 roblox-automation"], "in either order: neither mod waits for the other")

        await host.deliver(event(.sessionStarted, project: harness.projectB, ["id": .string("2"), "project": .string(harness.projectB)]))
        XCTAssertEqual(harness.said.suffix(2).sorted(), ["repoB 2 other-repo", "user 2 other-repo"])

        await host.deliver(event(.sessionStarted, project: nil, ["id": .string("3"), "project": .string("/")]))
        XCTAssertEqual(harness.said.suffix(1), ["user 3"], "an event with no project is only a user mod's")
        XCTAssertEqual(harness.toasts.count, 5)
    }

    func testEventPayloadsArePlainFreshSnapshots() async throws {
        try harness.writeMod("snap", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("limit.hit", (e: any) => { e.agent = "tampered"; $.toast(JSON.stringify(e)) })
          $.events.on("limit.hit", (e: any) => { $.toast(e.agent + " " + e.window + " " + e.resetsAt) })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(ModEvents.limit(.limitHit, agent: .claude, pool: nil, project: harness.projectA, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(harness.said, [
            #"{"agent":"tampered","resetsAt":"2027-01-15T08:00:00Z","window":null}"#,
            "claude null 2027-01-15T08:00:00Z",
        ])
    }

    func testTheReservedTaskEventsCanBeListenedFor() async throws {
        try harness.writeMod("tasks", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("task.done", () => {}); $.events.on("task.delegated", () => {}) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "tasks")?.state, .on)
    }

    func testTheExampleUserModRunsEndToEnd() async throws {
        try harness.writeMod("session-toasts", manifest: ModFixtures.sessionToasts.manifest, index: ModFixtures.sessionToasts.index)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "session-toasts")?.state, .on)
        XCTAssertEqual(status(host, "session-toasts")?.permissions, [.events])
        XCTAssertEqual(status(host, "session-toasts")?.description, "Toasts when a session waits for you")

        let session = Session(id: "S9", cwd: harness.projectA, title: "Port the lobby", state: .waitingPermission, agentKind: .codex)
        await host.deliver(try XCTUnwrap(ModEvents.session(session, change: .state(from: .working))))
        await host.deliver(try XCTUnwrap(ModEvents.session(session, change: .created)))   // nobody listens for this one

        XCTAssertEqual(harness.said, ["codex is waiting: Port the lobby"])
        XCTAssertEqual(harness.toasts.first?.tone, .attention)
        XCTAssertEqual(harness.toasts.first?.mod, "session-toasts")
    }

    // MARK: - Commands

    func testCommandsListRunAndMatchTheirShortcut() async throws {
        try harness.writeMod("cmds", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "hello", title: "Say hello", shortcut: "opt+shift+p", run: () => $.toast("hello!") })
          $.command.add({ id: "quiet", title: "Do nothing", run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let commands = host.commands(for: nil)
        XCTAssertEqual(commands.map(\.title), ["Do nothing", "Say hello"])
        let hello = try XCTUnwrap(commands.first { $0.id == "hello" })
        XCTAssertEqual(hello.mod, ModID(scope: .user, name: "cmds"))
        XCTAssertEqual(hello.shortcut?.label, "⌥⇧P")

        host.run(hello)
        await host.idle()
        XCTAssertEqual(harness.said, ["hello!"])

        XCTAssertEqual(host.command(forKeyCode: 35, modifiers: [.option, .shift], project: nil), hello)
        XCTAssertNil(host.command(forKeyCode: 35, modifiers: [.option], project: nil))
    }

    func testARepoModsCommandsBelongToItsProject() async throws {
        try harness.writeMod("repo-cmd", in: harness.repoMods(harness.projectA), permissions: ["commands"], index: """
        export function register($: LinkC): void { $.command.add({ id: "x", title: "X", shortcut: "ctrl+opt+x", run() {} }) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.commands(for: harness.projectA).map(\.id), ["x"])
        XCTAssertEqual(host.commands(for: harness.projectB), [])
        XCTAssertEqual(host.commands(for: nil), [])
        XCTAssertNotNil(host.command(forKeyCode: 7, modifiers: [.control, .option], project: harness.projectA))
        XCTAssertNil(host.command(forKeyCode: 7, modifiers: [.control, .option], project: harness.projectB))
    }

    func testAShortcutThatClashesIsRefusedWhenTheModLoads() async throws {
        try harness.writeMod("a-first", permissions: ["commands"], index: """
        export function register($: LinkC): void { $.command.add({ id: "one", title: "One", shortcut: "opt+shift+p", run() {} }) }
        """)
        try harness.writeMod("b-second", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "two", title: "Two", shortcut: "Opt+Shift+P", run() {} })
        }
        """)
        try harness.writeMod("c-builtin", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "three", title: "Three", shortcut: "cmd+k", run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "a-first")?.state, .on)
        XCTAssertEqual(status(host, "b-second")?.lastError,
                       #"mod b-second: shortcut "Opt+Shift+P" is already used by mod a-first (index.ts:2)"#)
        XCTAssertEqual(status(host, "c-builtin")?.lastError, #"mod c-builtin: shortcut "cmd+k" is already used by linkC (index.ts:2)"#)
        XCTAssertEqual(host.commands(for: nil).map(\.id), ["one"], "the refused mods registered nothing")
    }

    func testBadCommandsAreRefused() async throws {
        let calls = [
            ("no-title", #"{ id: "x", run() {} }"#, "$.command.add needs a title"),
            ("no-run", #"{ id: "x", title: "X" }"#, "$.command.add needs a run function"),
            ("bad-shortcut", #"{ id: "x", title: "X", shortcut: "p", run() {} }"#, #"shortcut "p" needs ⌘, ⌃ or ⌥ as well"#),
            ("not-object", #""x""#, "$.command.add needs an object"),
        ]
        for (name, argument, _) in calls {
            try harness.writeMod(name, permissions: ["commands"], index: "export function register($: LinkC): void {\n  $.command.add(\(argument) as any)\n}")
        }
        try harness.writeMod("twice", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "x", title: "X", run() {} })
          $.command.add({ id: "x", title: "Y", run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, expected) in calls {
            XCTAssertEqual(status(host, name)?.lastError, "mod \(name): \(expected) (index.ts:2)")
        }
        XCTAssertEqual(status(host, "twice")?.lastError, #"mod twice: command "x" is already added (index.ts:3)"#)
    }

    func testARunawayCommandTurnsItsModOff() async throws {
        try harness.writeMod("hang", permissions: ["commands"], index: """
        export function register($: LinkC): void { $.command.add({ id: "x", title: "X", run() { while (true) {} } }) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(status(host, "hang")?.state, .error)
        XCTAssertEqual(host.commands(for: nil), [])
    }

    // MARK: - Store

    func testAStoreRoundTripIsSavedPerMod() async throws {
        let counter = """
        export function register($: LinkC): void {
          const seen: number = $.store.get("seen") ?? 0
          $.store.set("seen", seen + 1)
          $.store.set("shape", { list: [1, 2], name: "x" })
          $.toast("seen " + (seen + 1) + " " + JSON.stringify($.store.get("shape")))
        }
        """
        try harness.writeMod("counter-a", index: counter)
        try harness.writeMod("counter-b", index: counter)
        var host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, [#"seen 1 {"list":[1,2],"name":"x"}"#, #"seen 1 {"list":[1,2],"name":"x"}"#])

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said.suffix(2), [#"seen 2 {"list":[1,2],"name":"x"}"#, #"seen 2 {"list":[1,2],"name":"x"}"#])
    }

    func testAStoreWriteFailureTurnsTheModOff() async throws {
        try FileManager.default.createDirectory(at: harness.root, withIntermediateDirectories: true)
        try Data("a file where the store folder should be".utf8).write(to: harness.storeDirectory)
        try harness.writeMod("unsaved", index: #"export function register($: LinkC): void { $.store.set("k", 1) }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "unsaved")?.state, .error)
        XCTAssertTrue(status(host, "unsaved")?.lastError?.contains("$.store: could not save") == true, status(host, "unsaved")?.lastError ?? "")
    }

    // MARK: - Hot reload

    func testHotReloadCallsUnregisterDropsEverythingAndRegistersAgain() async throws {
        // `unregister` gets no `$`: the mod keeps the one `register` was handed.
        func source(_ version: String) -> String {
            """
            let api: LinkC
            export function register($: LinkC): void {
              api = $
              $.toast("register \(version)")
              $.events.on("session.started", () => $.toast("event \(version)"))
              $.command.add({ id: "cmd-\(version)", title: "Command \(version)", shortcut: "opt+shift+p", run() {} })
            }
            export function unregister(): void { api.toast("unregister \(version)") }
            """
        }
        let folder = try harness.writeMod("live", permissions: ["events", "commands"], index: source("v1"))
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(harness.said, ["register v1", "event v1"])
        XCTAssertEqual(host.commands(for: nil).map(\.id), ["cmd-v1"])

        try Data(source("v2").utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)

        XCTAssertEqual(status(host, "live")?.state, .on)
        XCTAssertEqual(harness.said.suffix(2), ["unregister v1", "register v2"], "the old mod is told first, then the new one registers")
        // v2 reuses v1's shortcut: it could only register because v1's commands were dropped first.
        XCTAssertEqual(host.commands(for: nil).map(\.id), ["cmd-v2"], "v1's command was dropped")
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(harness.said.last, "event v2")
        XCTAssertEqual(harness.said.filter { $0 == "event v1" }.count, 1, "v1's listener was dropped")
    }

    func testReloadCallsTheOldModsUnregister() async throws {
        let folder = try harness.writeMod("bye", index: """
        export function register($: LinkC): void { $.toast("hi") }
        export function unregister(): void { throw new Error("goodbye from unregister") }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try Data("export function register($: LinkC): void { $.toast('hi again') }  ".utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)

        XCTAssertEqual(harness.toastTexts, ["mod bye: hi", "mod bye: goodbye from unregister (index.ts:2)", "mod bye: hi again"],
                       "an unregister that throws is reported, and the reload goes on")
        XCTAssertEqual(status(host, "bye")?.state, .on)
        XCTAssertEqual(status(host, "bye")?.lastError, "mod bye: goodbye from unregister (index.ts:2)")
    }

    func testAnUnchangedModIsNotReloaded() async throws {
        try harness.writeMod("steady", index: #"export function register($: LinkC): void { $.toast("registered") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        harness.watchers.fire()
        await harness.settleReload(host)
        await host.rescan()
        XCTAssertEqual(harness.said, ["registered"])
    }

    func testEditingAFileThatWasBrokenBringsTheModBack() async throws {
        let folder = try harness.writeMod("mend", index: "export function register($: LinkC): void { throw new Error('nope') }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "mend")?.state, .error)
        try Data("export function register($: LinkC): void { $.toast('fixed') }\n".utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(status(host, "mend")?.state, .on)
        XCTAssertNil(status(host, "mend")?.lastError)
        XCTAssertEqual(harness.said.last, "fixed")
    }

    func testAnImportedFileChangingReloadsTheMod() async throws {
        let folder = try harness.writeMod("deps", index: """
        import { word } from "./word"
        export function register($: LinkC): void { $.toast(word) }
        """, files: ["word.ts": #"export const word = "one""#])
        let host = try harness.makeHost()
        await host.start(projects: [])
        try Data(#"export const word = "three""#.utf8).write(to: folder.appendingPathComponent("word.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.said, ["one", "three"])
    }

    func testANewAndARemovedModFolderAreSeenOnTheNextChange() async throws {
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.mods, [])
        let folder = try harness.writeMod("arrives", index: #"export function register($: LinkC): void { $.toast("arrived") }"#)
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(status(host, "arrives")?.state, .on)

        try FileManager.default.removeItem(at: folder)
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(host.mods, [])
    }

    func testChangesWithinTheDelayCollapseIntoOneReload() async throws {
        let folder = try harness.writeMod("burst", index: #"export function register($: LinkC): void { $.toast("v1") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try Data(#"export function register($: LinkC): void { $.toast("v22") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        for _ in 0..<10_000 where harness.clock.pendingSleeps.isEmpty { await Task.yield() }
        harness.clock.advance(by: .milliseconds(200))
        harness.watchers.fire()   // another write 200 ms later: the 300 ms starts over
        await harness.letTasksRun(host)
        harness.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(harness.said, ["v1"], "300 ms after the last write has not passed yet")
        await harness.settleReload(host)
        XCTAssertEqual(harness.said, ["v1", "v22"])
    }

    func testEachFolderThatCanBeWatchedIsWatched() async throws {
        try harness.writeMod("repo-mod", in: harness.repoMods(harness.projectA), index: "export function register($) {}")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])
        let watched = Set(harness.watchers.started.map(\.root.path))
        XCTAssertEqual(
            watched, [harness.userMods.path, harness.repoMods(harness.projectA).path, harness.projectB],
            "projectB has no .linkc/mods yet, so its own folder is watched for one")
    }

    func testAFolderThatCannotBeWatchedIsReported() async throws {
        harness.watchers.failing = [harness.userMods.path]
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.toastTexts, ["mods: hot reload is off for \(harness.userMods.path): no watching \(harness.userMods.path)"])
    }

    // MARK: - Turning mods on and off

    func testTurningAModOffUnregistersItAndOnLoadsItAgain() async throws {
        try harness.writeMod("toggle", permissions: ["events"], index: """
        let api: LinkC
        export function register($: LinkC): void {
          api = $
          $.toast("on")
          $.events.on("session.started", () => $.toast("heard"))
        }
        export function unregister(): void { api.toast("unregistered") }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let id = ModID(scope: .user, name: "toggle")

        await host.setEnabled(id, false)
        XCTAssertEqual(status(host, "toggle")?.state, .off)
        XCTAssertEqual(harness.said, ["on", "unregistered"])
        await host.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(harness.said.count, 2, "an off mod hears nothing")

        // The choice is kept across launches.
        let relaunched = try harness.makeHost()
        await relaunched.start(projects: [])
        XCTAssertEqual(status(relaunched, "toggle")?.state, .off)
        XCTAssertEqual(harness.said.count, 2)

        await relaunched.setEnabled(id, true)
        XCTAssertEqual(status(relaunched, "toggle")?.state, .on)
        await relaunched.deliver(event(.sessionStarted, project: nil))
        XCTAssertEqual(harness.said.suffix(2), ["on", "heard"])
    }

    func testTurningAFailedModOnTriesItAgain() async throws {
        let folder = try harness.writeMod("retry", index: "export function register($: LinkC): void { throw new Error('first') }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "retry")?.state, .error)
        try Data("export function register($: LinkC): void { $.toast('second try') }  ".utf8).write(to: folder.appendingPathComponent("index.ts"))
        await host.setEnabled(ModID(scope: .user, name: "retry"), true)
        XCTAssertEqual(status(host, "retry")?.state, .on)
        XCTAssertEqual(harness.said.last, "second try")
    }

    // MARK: - Trust

    private func repoModID(_ project: String, _ name: String = "progress") -> ModID { ModID(scope: .repo(project: project), name: name) }

    func testARepoModAsksOnceAndRunsOnceTrusted() async throws {
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), permissions: ["events", "fs:read", "data"],
                             index: #"export function register($: LinkC): void { $.toast("progress is on") }"#)
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)
        XCTAssertEqual(harness.asked.first?.title, #"Trust mod "progress" from roblox-automation?"#)
        XCTAssertEqual(harness.asked.first?.detail, "It can: watch agent activity, read files in this repo, receive agent data.")
        XCTAssertEqual(host.mods.first?.state, .on)
        XCTAssertEqual(harness.said, ["progress is on"])

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "the answer was kept")
        XCTAssertEqual(host.mods.first?.state, .on)
    }

    func testAUserModIsTrustedByBeingInstalled() async throws {
        try harness.writeMod("mine", index: "export function register($) {}")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.asked.count, 0)
        XCTAssertEqual(host.mods.first?.state, .on)
    }

    func testADeclinedModDoesNotRunAndIsNotAskedAgain() async throws {
        let folder = try harness.writeMod("progress", in: harness.repoMods(harness.projectA),
                                          index: #"export function register($: LinkC): void { $.toast("must not run") }"#)
        harness.trustAnswer = false
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let id = repoModID(harness.projectA)
        XCTAssertEqual(host.mods.first?.state, .declined)
        XCTAssertEqual(harness.said, [])

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "a decline is kept for this version")
        XCTAssertEqual(host.mods.first?.state, .declined)

        // The user changes their mind in Settings > Mods.
        await host.trust(id)
        XCTAssertEqual(host.mods.first?.state, .on)
        XCTAssertEqual(harness.said, ["must not run"])
        XCTAssertEqual(harness.asked.count, 1, "trusting from Settings is the answer: no second prompt")

        // And a new version is a different mod: it asks again, decline or not.
        try Data(#"{ "name": "progress", "version": "1.1.0", "permissions": [] }"#.utf8).write(to: folder.appendingPathComponent("mod.json"))
        harness.trustAnswer = false
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(host.mods.first?.state, .declined)
    }

    func testChangedPermissionsAskAgain() async throws {
        let folder = try harness.writeMod("progress", in: harness.repoMods(harness.projectA), permissions: ["events"],
                                          index: "export function register($) {}")
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        try Data(#"{ "name": "progress", "version": "1.0.0", "permissions": ["events", "fs:read"] }"#.utf8)
            .write(to: folder.appendingPathComponent("mod.json"))
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.asked.last?.detail, "It can: watch agent activity, read files in this repo.")
    }

    func testAModThatChangesWhileRunningAsksBeforeItRunsAgain() async throws {
        let folder = try harness.writeMod("progress", in: harness.repoMods(harness.projectA), permissions: ["events"],
                                          index: #"export function register($: LinkC): void { $.toast("v1") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        // A pull brings a new version that asks for more.
        try Data(#"{ "name": "progress", "version": "2.0.0", "permissions": ["events", "sessions:send"] }"#.utf8)
            .write(to: folder.appendingPathComponent("mod.json"))
        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.trustAnswer = false
        harness.watchers.fire()
        await harness.settleReload(host)

        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(host.mods.first?.state, .declined)
        XCTAssertEqual(harness.said, ["v1"], "v2 never ran")
    }

    // MARK: - Trust asks again when the code changes

    private func progressMod(_ index: String, version: String = "1.0.0", permissions: [String] = ["events"]) throws -> URL {
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), version: version, permissions: permissions, index: index)
    }

    func testUnchangedCodeKeepsTheAnswerWhateverElseIsInTheFolder() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        try Data("notes".utf8).write(to: folder.appendingPathComponent("README.md"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("data.json"))
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "neither file is code")
        XCTAssertEqual(host.mods.first?.state, .on)
    }

    func testAChangedTypeScriptFileAsksAgainAfterARelaunchAndSaysWhy() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.first?.reason, .firstAsk)
        XCTAssertNil(harness.asked.first?.why)

        try Data(#"export function register($: LinkC): void { $.toast("v1 but different") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.trustAnswer = false
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])

        XCTAssertEqual(harness.asked.count, 2)
        let request = try XCTUnwrap(harness.asked.last)
        XCTAssertEqual(request.reason, .codeChanged(previously: .trusted))
        XCTAssertEqual(request.title, #"Trust mod "progress" from roblox-automation?"#)
        XCTAssertEqual(request.why, "Its code changed since you trusted it.")
        XCTAssertEqual(host.mods.first?.state, .declined)
        XCTAssertEqual(host.mods.first?.note, "Its code changed since you trusted it.", "Settings > Mods says why it waits")
        XCTAssertEqual(harness.said, ["v1"], "the changed code never ran")
    }

    func testAChangedImportedFileOrManifestAsksAgain() async throws {
        let folder = try progressMod(#"import { n } from "./lib/n"; export function register($: LinkC): void { $.toast("n=" + n) }"#)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try Data("export const n = 1".utf8).write(to: folder.appendingPathComponent("lib/n.ts"))
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        try Data("export const n = 2".utf8).write(to: folder.appendingPathComponent("lib/n.ts"))
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 2, "a helper file is code")
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .trusted))

        // The same version and permissions, with only a description added to mod.json.
        try Data(#"{ "name": "progress", "version": "1.0.0", "description": "now described", "permissions": ["events"] }"#.utf8)
            .write(to: folder.appendingPathComponent("mod.json"))
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 3, "mod.json is code")
    }

    func testACodeOnlyEditOfARunningRepoModAsksBeforeTheNewCodeRuns() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)
        XCTAssertEqual(host.mods.first?.state, .on)

        // Saved by hand, or by an agent: same version, same permissions, new code.
        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.trustAnswer = false
        harness.watchers.fire()
        await harness.settleReload(host)

        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .trusted))
        XCTAssertEqual(host.mods.first?.state, .declined)
        XCTAssertEqual(harness.said, ["v1"], "v2 never ran")
    }

    func testTrustedCodeEditedAndTrustedAgainRunsTheNewCode() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(host.mods.first?.state, .on)
        XCTAssertEqual(harness.said, ["v1", "v2"])

        // Touching the file without changing it is no new code.
        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.said, ["v1", "v2", "v2"])
    }

    func testADeclinedModWhoseCodeChangedIsAskedAgain() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        harness.trustAnswer = false
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.first?.state, .declined)

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "the decline holds while the code does not change")

        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .declined))
        XCTAssertEqual(harness.asked.last?.why, "Its code changed since you declined it.")
    }

    func testAnAnswerSavedBeforeTheCodeHashExistedIsAskedOnceMoreAsAFirstAsk() async throws {
        _ = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        let manifest = ModManifest(name: "progress", version: "1.0.0", permissions: [.events])
        let old = """
        { "answers": { "\(harness.projectA)": { "progress": {
            "version": "1.0.0", "permissionsHash": "\(manifest.permissionsHash)", "answer": "trusted" } } }, "turnedOff": [] }
        """
        harness.defaults.set(Data(old.utf8), forKey: ModTrustStore.key)
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)
        XCTAssertEqual(harness.asked.first?.reason, .firstAsk)
        XCTAssertEqual(host.mods.first?.state, .on)

        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "and the new answer holds")
    }

    func testAUserModIsNeverAskedWhenItsCodeChanges() async throws {
        let folder = try harness.writeMod("mine", index: #"export function register($: LinkC): void { $.toast("v1") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 0)
        XCTAssertEqual(harness.said, ["v1", "v2"])
    }

    func testCodeThatChangesWhileTheQuestionIsOpenRunsTheBytesThatWereAskedAboutAndTheNewCodeIsAskedAboutNext() async throws {
        let folder = try progressMod(#"import { n } from "./lib/n"; export function register($: LinkC): void { $.toast("n=" + n) }"#)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try Data("export const n = 1".utf8).write(to: folder.appendingPathComponent("lib/n.ts"))
        harness.whileAsking = { [harness] in
            harness?.whileAsking = nil
            try? Data("export const n = 2".utf8).write(to: folder.appendingPathComponent("lib/n.ts"))
        }
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 2, "the answer was for the first bytes, so the new ones are asked about")
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .trusted), "the first answer was for the first code")
        XCTAssertEqual(host.mods.first?.state, .on)
        XCTAssertEqual(harness.said, ["n=1", "n=2"], "what was asked about ran, and the new code ran only after it was asked about too")
    }

    func testTrustingInSettingsTrustsTheCodeThatIsThereNow() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        harness.trustAnswer = false
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        await host.trust(repoModID(harness.projectA))
        XCTAssertEqual(host.mods.first?.state, .on)

        try Data(#"export function register($: LinkC): void { $.toast("v2") }"#.utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 2, "trusting v1 is not trusting v2")
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .trusted))
    }

    func testARepoModWithAFileThatCannotBeReadFailsLoudlyAndIsNotAsked() async throws {
        let folder = try progressMod("export function register($) {}")
        let outside = harness.root.appendingPathComponent("elsewhere.ts")
        try Data("export const x = 1".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("sneaky.ts"), withDestinationURL: outside)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.first?.state, .error)
        XCTAssertEqual(host.mods.first?.lastError, "mod progress: sneaky.ts is outside the mod folder (it is a link to somewhere else) (sneaky.ts)")
        XCTAssertEqual(harness.asked.count, 0)
        XCTAssertEqual(harness.toasts.count, 0, "a repo's own mistake is listed and logged, not shown")
    }

    func testARepoModOfAProjectThatLeavesTheListIsUnloaded() async throws {
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), index: #"export function register($: LinkC): void { $.toast("a") }"#)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.count, 1)
        await host.setProjects([harness.projectB])
        XCTAssertEqual(host.mods, [])
    }

    func testTheListIsUserModsFirstThenByProjectAndName() async throws {
        try harness.writeMod("zeta", index: "export function register($) {}")
        try harness.writeMod("alpha", index: "export function register($) {}")
        try harness.writeMod("mid", in: harness.repoMods(harness.projectB), index: "export function register($) {}")
        try harness.writeMod("first", in: harness.repoMods(harness.projectA), index: "export function register($) {}")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])
        XCTAssertEqual(host.mods.map(\.name), ["alpha", "zeta", "mid", "first"], "other-repo comes before roblox-automation")
        XCTAssertEqual(host.mods.map(\.projectName), [nil, nil, "other-repo", "roblox-automation"])
    }

    // MARK: - The code that runs is the code that was hashed

    /// A mod whose command requires `./lib/lazy` only when it runs, after the mod has started.
    @discardableResult
    private func lazyMod(_ name: String = "progress", in directory: URL? = nil, files: [String: String] = [:]) throws -> URL {
        try harness.writeMod(name, in: directory ?? harness.repoMods(harness.projectA), permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run: () => { $.toast(String(require("./lib/lazy").value)) } })
        }
        """, files: files)
    }

    func testALazilyRequiredModuleRunsTheBytesThatWereHashedNotWhatIsOnDiskNow() async throws {
        let folder = try lazyMod(files: ["lib/lazy.ts": "export const value = 'hashed'"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.first?.state, .on)

        try Data("export const value = 'swapped in after the trust answer'".utf8).write(to: folder.appendingPathComponent("lib/lazy.ts"))
        host.run(try XCTUnwrap(host.commands(for: harness.projectA).first))
        await host.idle()
        XCTAssertEqual(harness.said, ["hashed"])
        XCTAssertEqual(host.mods.first?.state, .on)
    }

    func testAUserModsLazilyRequiredModuleRunsItsSnapshotToo() async throws {
        let folder = try lazyMod(in: harness.userMods, files: ["lib/lazy.ts": "export const value = 'as loaded'"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        try Data("export const value = 'edited since'".utf8).write(to: folder.appendingPathComponent("lib/lazy.ts"))
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(harness.said, ["as loaded"])
    }

    func testAModuleThatAppearsAfterTheSnapshotWasTakenCannotBeFound() async throws {
        let folder = try lazyMod()
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try Data("export const value = 'never hashed'".utf8).write(to: folder.appendingPathComponent("lib/lazy.ts"))
        host.run(try XCTUnwrap(host.commands(for: harness.projectA).first))
        await host.idle()
        XCTAssertEqual(harness.said, [])
        XCTAssertEqual(host.mods.first?.state, .error)
        XCTAssertTrue(host.mods.first?.lastError?.contains(#"cannot find "./lib/lazy""#) == true, host.mods.first?.lastError ?? "")
    }

    func testAReloadTakesANewSnapshot() async throws {
        let folder = try lazyMod(files: ["lib/lazy.ts": "export const value = 'one'"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        try Data("export const value = 'two'".utf8).write(to: folder.appendingPathComponent("lib/lazy.ts"))
        harness.watchers.fire(path: folder.appendingPathComponent("lib/lazy.ts").path)
        await harness.settleReload(host)
        XCTAssertEqual(host.mods.first?.state, .on)
        host.run(try XCTUnwrap(host.commands(for: harness.projectA).first))
        await host.idle()
        XCTAssertEqual(harness.said, ["two"])
    }

    func testEditingATypeScriptFileInASubfolderReloadsTheModAndAsksAgain() async throws {
        let folder = try lazyMod(files: ["lib/lazy.ts": "export const value = 'one'"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        try Data("export const value = 'two'".utf8).write(to: folder.appendingPathComponent("lib/lazy.ts"))
        harness.trustAnswer = false
        harness.watchers.fire(path: folder.appendingPathComponent("lib/lazy.ts").path)
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.asked.last?.reason, .codeChanged(previously: .trusted))
        XCTAssertEqual(host.mods.first?.state, .declined)
        XCTAssertEqual(host.commands(for: harness.projectA), [], "the changed code did not run")
    }

    func testAnImportIntoAHiddenPathOrNodeModulesIsRefused() async throws {
        let files = [
            ".hidden/secret.ts": "export const x = 1", "node_modules/pkg/index.ts": "export const x = 1",
            "lib/.private.ts": "export const x = 1", ".root.ts": "export const x = 1", "lib/plain.ts": "export const x = 1",
        ]
        let cases: [(name: String, spec: String)] = [
            ("hidden-folder", "./.hidden/secret"), ("hidden-folder-with-extension", "./.hidden/secret.ts"),
            ("dependency", "./node_modules/pkg/index"), ("dependency-folder", "./node_modules/pkg"),
            ("hidden-file", "./lib/.private"), ("hidden-root-file", "./.root"), ("round-the-corner", "./lib/../.hidden/secret"),
        ]
        for (name, spec) in cases {
            try harness.writeMod(name, index: """
            import { x } from "\(spec)"
            export function register($: LinkC): void { $.toast(String(x)) }
            """, files: files)
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, spec) in cases {
            let status = try XCTUnwrap(status(host, name))
            XCTAssertEqual(status.state, .error, spec)
            XCTAssertTrue(status.lastError?.hasPrefix(#"mod \#(name): import "\#(spec)" refused: "#) == true, "\(spec): \(status.lastError ?? "")")
            XCTAssertTrue(status.lastError?.hasSuffix("(index.ts:1)") == true, "\(spec): \(status.lastError ?? "")")
        }
        XCTAssertEqual(harness.said, [])
    }

    func testAnImportOfAnOrdinaryFileNextToThemStillWorks() async throws {
        try harness.writeMod("plain", index: """
        import { x } from "./lib/plain"
        export function register($: LinkC): void { $.toast("x=" + x) }
        """, files: [".hidden/secret.ts": "export const x = 0", "node_modules/pkg/index.ts": "export const x = 0", "lib/plain.ts": "export const x = 1"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, ["x=1"])
    }

    func testEditingHiddenOrDependencyFilesNeitherChangesTheAnswerNorIsRun() async throws {
        let folder = try progressMod(#"export function register($: LinkC): void { $.toast("v1") }"#)
        var host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)

        for (path, text) in [(".hidden/x.ts", "export {}"), ("node_modules/pkg/y.ts", "export {}"), ("lib/.z.ts", "export {}")] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent(path))
        }
        host.stop()
        host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "none of them is code, so the answer holds")
        XCTAssertEqual(host.mods.first?.state, .on)
    }
}

extension ModWebContent {
    /// What the mod published last, decoded.
    @MainActor var published: JSONValue? {
        page.json.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
}
