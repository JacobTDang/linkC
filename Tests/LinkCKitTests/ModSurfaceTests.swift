import XCTest
@testable import LinkCKit

/// Tabs, inspector and sidebar sections and bar widgets: what a mod registers, what its render draws, and
/// what turns it off.
@MainActor
final class ModSurfaceTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    private func settleRenders(_ host: ModHost) async { await host.idle() }

    private func surface(_ host: ModHost, _ kind: ModSurface.Kind, project: String? = nil, _ id: String = "x") -> ModSurface? {
        host.surfaces(kind, project: project).first { $0.surfaceID == id }
    }

    // MARK: - Drawing

    func testATabIsDrawnFromItsRender() async throws {
        try harness.writeMod("drawer", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "Overview", () => [$.ui.Text({ text: "hi", tone: "secondary" }), $.ui.Meter({ label: "a", value: 0.5 })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let tab = try XCTUnwrap(surface(host, .tab))
        XCTAssertEqual(tab.title, "Overview")
        XCTAssertEqual(tab.mod, ModID(scope: .user, name: "drawer"))
        XCTAssertEqual(tab.elements, [.text("hi", tone: .secondary, bold: false), .meter(label: "a", value: 0.5, detail: nil)])
    }

    func testEverySurfaceKindIsDrawn() async throws {
        try harness.writeMod("all", permissions: ["tab", "inspector", "sidebar", "bar", "canvas"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: "tab" })])
          $.inspector.section("x", "I", () => [$.ui.Text({ text: "inspector" })])
          $.sidebar.section("x", "S", () => [$.ui.Text({ text: "sidebar" })])
          $.bar.widget("x", () => [$.ui.Text({ text: "bar" })])
          $.canvas.section("x", "C", () => [$.ui.Text({ text: "canvas" })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (kind, text) in [(ModSurface.Kind.tab, "tab"), (.inspector, "inspector"), (.sidebar, "sidebar"), (.bar, "bar"),
                             (.canvas, "canvas")] {
            XCTAssertEqual(surface(host, kind)?.elements, [.text(text, tone: .primary, bold: false)], "\(kind)")
        }
        XCTAssertEqual(surface(host, .bar)?.title, "", "a bar widget has no title")
        XCTAssertEqual(surface(host, .inspector)?.title, "I")
        XCTAssertEqual(surface(host, .canvas)?.title, "C")
    }

    func testEverySurfaceNamesThePermissionItNeeds() async throws {
        let calls = [
            ("tab", #"$.tab.add("x", "T", () => [])"#),
            ("inspector", #"$.inspector.section("x", "T", () => [])"#),
            ("sidebar", #"$.sidebar.section("x", "T", () => [])"#),
            ("bar", #"$.bar.widget("x", () => [])"#),
            ("canvas", #"$.canvas.section("x", "T", () => [])"#),
        ]
        for (index, (permission, call)) in calls.enumerated() {
            try harness.writeMod("none-\(index)", index: "export function register($: LinkC): void {\n  \(call)\n}")
            _ = permission
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (index, (permission, _)) in calls.enumerated() {
            XCTAssertEqual(status(host, "none-\(index)")?.lastError, #"mod none-\#(index): permission "\#(permission)" not declared in mod.json (index.ts:2)"#)
        }
        XCTAssertEqual(host.surfaces.count, 0)
    }

    func testTheElementBuildersNeedNoPermission() async throws {
        try harness.writeMod("plain", index: """
        export function register($: LinkC): void { $.toast(JSON.stringify($.ui.Divider())) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, [#"{"type":"Divider"}"#])
    }

    func testABuilderRefusesBadFieldsAtTheLineThatMadeThem() async throws {
        let calls = [
            ("text", #"$.ui.Text({ text: 5 })"#, "Text needs text, a string"),
            ("font", #"$.ui.Text({ text: "a", font: "serif" })"#, #"Text has no field "font" (it has the fields text, tone, bold, color)"#),
            ("nested", #"$.ui.Column({ children: [{ type: "Text" }] })"#, "children[0]: Text needs text, a string"),
            ("meter", #"$.ui.Meter({ label: "a", value: 7 })"#, "Meter value is 7.0, but it must be from 0 to 1"),
            ("args", "$.ui.Text(5)", "$.ui.Text needs an object of fields"),
        ]
        for (name, call, _) in calls { try harness.writeMod(name, index: "export function register($: LinkC): void {\n  \(call)\n}") }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, message) in calls {
            XCTAssertEqual(status(host, name)?.lastError, "mod \(name): \(message) (index.ts:2)")
        }
    }

    func testBadSurfaceArgumentsAreRefused() async throws {
        let calls = [
            ("no-id", #"$.tab.add("", "T", () => [])"#, "$.tab.add needs an id"),
            ("no-title", #"$.tab.add("x", 5, () => [])"#, "$.tab.add needs a title"),
            ("no-render", #"$.tab.add("x", "T", 5)"#, "$.tab.add needs a render function"),
            ("bar-render", #"$.bar.widget("x", "T")"#, "$.bar.widget needs a render function"),
        ]
        for (name, call, _) in calls { try harness.writeMod(name, permissions: ["tab", "bar"], index: "export function register($: LinkC): void {\n  \(call) as any\n}") }
        try harness.writeMod("twice", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [])
          $.tab.add("x", "U", () => [])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, message) in calls { XCTAssertEqual(status(host, name)?.lastError, "mod \(name): \(message) (index.ts:2)") }
        XCTAssertEqual(status(host, "twice")?.lastError, #"mod twice: tab "x" is already added (index.ts:3)"#)
    }

    // MARK: - Failing loud

    func testARenderThatThrowsTurnsTheModOffAndSaysWhere() async throws {
        try harness.writeMod("thrower", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            throw new Error("boom")
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "thrower")?.state, .error)
        XCTAssertEqual(status(host, "thrower")?.lastError, "mod thrower: boom (index.ts:3)")
        XCTAssertEqual(harness.toastTexts, ["mod thrower: boom (index.ts:3)"])
        XCTAssertEqual(host.surfaces.count, 0)
    }

    func testARenderThatReturnsSomethingInvalidTurnsTheModOff() async throws {
        let renders = [
            ("string", #"() => "hello""#, #"tab "x": a render must return an array of elements, not a string"#),
            ("nothing", "() => {}", #"tab "x": a render returned nothing: it must return an array of elements"#),
            ("hand-built", #"() => [{ type: "Text", text: 5 }]"#, #"tab "x": [0]: Text needs text, a string"#),
            ("not-an-element", "() => [42]", #"tab "x": [0]: an element is an object made with $.ui.*, not a number"#),
        ]
        for (name, render, _) in renders {
            try harness.writeMod(name, permissions: ["tab"], index: "export function register($: LinkC): void { $.tab.add(\"x\", \"T\", (\(render)) as any) }")
        }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, message) in renders {
            XCTAssertEqual(status(host, name)?.state, .error, name)
            XCTAssertEqual(status(host, name)?.lastError, "mod \(name): \(message)")
        }
    }

    func testABarWidgetThatIsMoreThanOneLineTurnsTheModOff() async throws {
        try harness.writeMod("tall", permissions: ["bar"], index: """
        export function register($: LinkC): void { $.bar.widget("x", () => [$.ui.Column({ children: [] })]) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "tall")?.lastError,
                       #"mod tall: bar "x": [0]: a bottom-bar widget is one line: only Text, Meter, Button, Badge and Row of those"#)
    }

    func testASlowRenderIsCutOffAndTurnsTheModOff() async throws {
        try harness.writeMod("slow", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => { while (true) {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "slow")?.state, .error)
        XCTAssertEqual(status(host, "slow")?.lastError, "mod slow: ran longer than 250 ms and was stopped (index.ts:2)")
    }

    func testARenderMustBePure() async throws {
        try harness.writeMod("impure", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            $.ui.refresh()
            return []
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "impure")?.lastError, "mod impure: a render must be pure: $.ui.refresh is not allowed inside it (index.ts:3)")
    }

    func testAToastInARenderIsAnError() async throws {
        try harness.writeMod("noisy", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            $.toast("again")
            return []
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "noisy")?.lastError, "mod noisy: a render must be pure: $.toast is not allowed inside it (index.ts:3)")
        XCTAssertEqual(harness.said, [], "nothing was shown")
    }

    func testASoundInARenderIsAnError() async throws {
        try harness.writeMod("loud", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            $.sound("Glass")
            return []
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "loud")?.lastError, "mod loud: a render must be pure: $.sound is not allowed inside it (index.ts:3)")
        XCTAssertEqual(harness.played, [], "nothing was played")
    }

    func testDefiningAThemeInARenderIsAnError() async throws {
        try harness.writeMod("restyler", permissions: ["tab", "theme"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            $.theme.define({ name: "late", palette: {} as any })
            return []
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "restyler")?.lastError,
                       "mod restyler: a render must be pure: $.theme.define is not allowed inside it (index.ts:3)")
        XCTAssertEqual(host.themes, [], "no theme was defined")
    }

    // MARK: - Refresh

    func testRefreshDrawsAgain() async throws {
        try harness.writeMod("counter", permissions: ["tab", "commands"], index: """
        let n = 0
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: "count " + n })])
          $.command.add({ id: "bump", title: "Bump", run() { n += 1; $.ui.refresh(); $.ui.refresh() } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(surface(host, .tab)?.elements, [.text("count 0", tone: .primary, bold: false)])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        XCTAssertEqual(surface(host, .tab)?.elements, [.text("count 0", tone: .primary, bold: false)], "running a command waits for nothing")
        await settleRenders(host)
        XCTAssertEqual(surface(host, .tab)?.elements, [.text("count 1", tone: .primary, bold: false)])
    }

    func testAStoreWriteDrawsAgain() async throws {
        try harness.writeMod("saver", permissions: ["tab", "commands"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: "saved " + ($.store.get("n") ?? 0) })])
          $.command.add({ id: "save", title: "Save", run() { $.store.set("n", 7) } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await settleRenders(host)
        XCTAssertEqual(surface(host, .tab)?.elements, [.text("saved 7", tone: .primary, bold: false)])
    }

    func testAnEventCanRefreshAndAFailedRefreshTurnsTheModOff() async throws {
        try harness.writeMod("events", permissions: ["tab", "events"], index: """
        let broken = false
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => {
            if (broken) throw new Error("render broke")
            return [$.ui.Text({ text: "fine" })]
          })
          $.events.on("session.started", () => { broken = true; $.ui.refresh() })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(ModEvent(name: .sessionStarted, project: nil, payload: .object([:])))
        await settleRenders(host)
        XCTAssertEqual(status(host, "events")?.lastError, "mod events: render broke (index.ts:4)")
        XCTAssertEqual(host.surfaces.count, 0, "a mod that is off draws nothing")
    }

    // MARK: - Images

    func testAnImageIsResolvedInsideTheProjectAndRefusedOutsideIt() async throws {
        try Data("png".utf8).write(to: URL(fileURLWithPath: harness.projectA + "/sheet.png"))
        try harness.writeMod("pictures", in: harness.repoMods(harness.projectA), permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Column({ children: [$.ui.Image({ path: "sheet.png", maxHeight: 6 })] })])
        }
        """)
        try harness.writeMod("snoop", in: harness.repoMods(harness.projectA), permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => [$.ui.Image({ path: "../other-repo/secret.png" })]) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        guard case .column(let children)? = surface(host, .tab, project: harness.projectA)?.elements.first,
              case .image(let path, let height, _) = children[0] else { return XCTFail("no image: \(host.surfaces)") }
        XCTAssertTrue(path.hasSuffix("/roblox-automation/sheet.png"), path)
        XCTAssertEqual(height, 6)
        XCTAssertEqual(status(host, "snoop")?.lastError,
                       #"mod snoop: tab "x": Image "../other-repo/secret.png" is outside this repo: a repo mod sees only its own project"#)
    }

    // MARK: - Clicks

    func testAButtonAndAListRowRunTheirOnClick() async throws {
        try harness.writeMod("clicker", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [
            $.ui.Button({ title: "go", onClick: () => $.toast("button") }),
            $.ui.List({ items: [{ title: "row", onClick: () => $.toast("row") }, { title: "plain" }] }),
          ])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let tab = try XCTUnwrap(surface(host, .tab))
        guard case .button(_, let button, _, _) = tab.elements[0], case .list(let rows) = tab.elements[1], let row = rows[0].action else {
            return XCTFail("unexpected elements \(tab.elements)")
        }
        XCTAssertNil(rows[1].action)
        host.perform(button, in: tab)
        await host.idle()
        host.perform(row, in: tab)
        await host.idle()
        XCTAssertEqual(harness.said, ["button", "row"])
    }

    func testAClickThatThrowsTurnsTheModOff() async throws {
        try harness.writeMod("brittle", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Button({ title: "go", onClick: () => { throw new Error("clicked wrong") } })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let tab = try XCTUnwrap(surface(host, .tab))
        guard case .button(_, let action, _, _) = tab.elements[0] else { return XCTFail("no button") }
        host.perform(action, in: tab)
        await host.idle()
        XCTAssertEqual(status(host, "brittle")?.lastError, "mod brittle: clicked wrong (index.ts:2)")
        XCTAssertEqual(host.surfaces.count, 0)
    }

    func testAClickOnAnElementThatWasDrawnOverIsSaidInTheLog() async throws {
        try harness.writeMod("stale", permissions: ["tab", "commands"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Button({ title: "go", onClick: () => $.toast("old") })])
          $.command.add({ id: "again", title: "Again", run() { $.ui.refresh() } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let old = try XCTUnwrap(surface(host, .tab))
        guard case .button(_, let action, _, _) = old.elements[0] else { return XCTFail("no button") }
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await settleRenders(host)
        host.perform(action, in: old)
        await host.idle()
        XCTAssertEqual(harness.said, [])
        XCTAssertEqual(harness.logged.last, "mod stale: a click on an element that has been drawn over was ignored")
        XCTAssertEqual(status(host, "stale")?.state, .on)
    }

    // MARK: - Scope, reload and turning off

    func testARepoModsSurfacesBelongToItsProject() async throws {
        try harness.writeMod("only-a", in: harness.repoMods(harness.projectA), permissions: ["tab", "inspector"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "A", () => [$.ui.Text({ text: "a" })])
          $.inspector.section("x", "A", () => [$.ui.Text({ text: "a" })])
        }
        """)
        try harness.writeMod("everywhere", permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("y", "U", () => [$.ui.Text({ text: "u" })]) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])
        XCTAssertEqual(host.surfaces(.tab, project: harness.projectA).map(\.title), ["U", "A"], "user mods first")
        XCTAssertEqual(host.surfaces(.tab, project: harness.projectB).map(\.title), ["U"])
        XCTAssertEqual(host.surfaces(.tab, project: nil).map(\.title), ["U"])
        XCTAssertEqual(host.surfaces(.inspector, project: harness.projectB), [])
        XCTAssertEqual(host.surfaces(.inspector, project: harness.projectA).count, 1)
    }

    func testHotReloadDropsTheSurfacesAndDrawsTheNewOnes() async throws {
        func source(_ title: String) -> String {
            """
            export function register($: LinkC): void { $.tab.add("\(title)", "\(title)", () => [$.ui.Text({ text: "\(title)" })]) }
            """
        }
        let folder = try harness.writeMod("live", permissions: ["tab"], index: source("v1"))
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.surfaces.map(\.surfaceID), ["v1"])
        try Data(source("v2").utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(host.surfaces.map(\.surfaceID), ["v2"], "v1's tab was dropped")
    }

    func testTurningAModOffDropsItsSurfacesAndOnDrawsThemAgain() async throws {
        try harness.writeMod("toggle", permissions: ["tab", "bar"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: "t" })])
          $.bar.widget("x", () => [$.ui.Text({ text: "b" })])
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.surfaces.count, 2)
        let id = ModID(scope: .user, name: "toggle")
        await host.setEnabled(id, false)
        XCTAssertEqual(host.surfaces, [])
        await host.setEnabled(id, true)
        XCTAssertEqual(host.surfaces.count, 2)
    }

    func testARepoModsSurfacesGoWhenItsProjectLeaves() async throws {
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), permissions: ["tab"], index: """
        export function register($: LinkC): void { $.tab.add("x", "T", () => []) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.surfaces.count, 1)
        await host.setProjects([harness.projectB])
        XCTAssertEqual(host.surfaces, [])
    }

    // MARK: - The example mod

    func testTheProgressExampleDrawsAllFourSurfacesEndToEnd() async throws {
        try harness.writeMod("progress", in: harness.repoMods(harness.projectA), manifest: ModFixtures.progress.manifest, index: ModFixtures.progress.index)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host, "progress")?.state, .on, status(host, "progress")?.lastError ?? "")
        XCTAssertEqual(host.surfaces.map(\.kind), [.tab, .inspector, .sidebar, .bar])

        let tab = try XCTUnwrap(host.surfaces(.tab, project: harness.projectA).first)
        XCTAssertEqual(tab.title, "Progress")
        XCTAssertEqual(tab.elements.count, 6)
        XCTAssertEqual(tab.elements[0], .text("retest boo-louder", tone: .primary, bold: true))
        XCTAssertEqual(tab.elements[1], .meter(label: "run", value: 0.4, detail: "2/5"))
        guard case .list(let rows) = tab.elements[2] else { return XCTFail("no list") }
        XCTAssertEqual(rows.map(\.glyph), ["●", "◉", "○", "○", "○"])
        XCTAssertEqual(rows.map(\.detail), [nil, "now", nil, nil, nil])
        XCTAssertEqual(tab.elements[3], .divider)
        XCTAssertEqual(tab.elements[5], .markdown("**note** the sheet is in `progress/`"))

        // Click "step 4": every surface draws again from the new state.
        let fourth = try XCTUnwrap(rows[3].action)
        host.perform(fourth, in: tab)
        await settleRenders(host)
        XCTAssertEqual(host.surfaces(.bar, project: harness.projectA).first?.elements, [.text("run 4/5", tone: .attention, bold: false)])
        XCTAssertEqual(host.surfaces(.sidebar, project: harness.projectA).first?.elements, [.text("step 4 of 5", tone: .secondary, bold: false)])
        XCTAssertEqual(host.surfaces(.inspector, project: harness.projectA).first?.elements, [.meter(label: "run", value: 0.8, detail: nil)])
    }
}
