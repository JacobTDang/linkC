import XCTest
@testable import LinkCKit

/// `$.session.label` and `$.session.unlabel`: badges a mod puts on session rows in the project tree.
@MainActor
final class ModSessionLabelTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    private func snapshot(_ id: String, project: String, state: ModSessionSnapshot.State = .working) -> ModSessionSnapshot {
        ModSessionSnapshot(id: id, agent: "claude", title: "title of \(id)", project: project, state: state, since: "2027-01-15T08:00:00Z")
    }

    private let teal = ModColor(r: 0x2a, g: 0x9d, b: 0x8f)

    /// A mod whose `register` runs `body`, with `attempt(f)` that notes what a call threw, and a tab that
    /// shows the notes (`said`): a toast is held to three in ten seconds.
    private func labelMod(
        _ name: String, in directory: URL? = nil, permissions: [String] = ["sessions:label"], _ body: String
    ) throws {
        try harness.writeMod(name, in: directory, permissions: permissions + ["tab"], index: """
        export function register($: LinkC): void {
          const notes: string[] = []; const attempt = (f: () => void) => { try { f(); notes.push("ok") } catch (e: any) { notes.push("refused: " + e.message) } }
        \(body)
          $.tab.add("notes", "Notes", () => [$.ui.Text({ text: notes.join(" | ") })])
        }
        """)
    }

    /// What `attempt` noted in the mod's register.
    private func said(_ host: ModHost, _ name: String) -> [String] {
        guard case .text(let text, _, _, _)? = host.surfaces(.tab, project: nil).first(where: { $0.mod.name == name })?.elements.first
                ?? host.surfaces(.tab, project: harness.projectA).first(where: { $0.mod.name == name })?.elements.first else { return [] }
        return text.isEmpty ? [] : text.components(separatedBy: " | ")
    }

    private func user(_ name: String) -> ModID { ModID(scope: .user, name: name) }

    // MARK: - Permission

    func testLabellingNeedsItsOwnPermission() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("reader", permissions: ["sessions"], #"  $.session.label("a", { text: "tutor" })"#)
        try labelMod("unreader", permissions: ["sessions"], #"  $.session.unlabel("a")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "reader")?.lastError, #"mod reader: permission "sessions:label" not declared in mod.json (index.ts:3)"#)
        XCTAssertEqual(status(host, "unreader")?.lastError, #"mod unreader: permission "sessions:label" not declared in mod.json (index.ts:3)"#)
        XCTAssertEqual(host.sessionLabels, [:])
    }

    func testThePermissionIsInTheTrustPrompt() throws {
        let manifest = try ModManifest.parse(
            Data(#"{ "name": "tags", "version": "1.0.0", "permissions": ["sessions:label"] }"#.utf8), folderName: "tags")
        XCTAssertEqual(manifest.permissions, [.sessionsLabel])
        XCTAssertEqual(manifest.capabilitySummary, "It can: label your sessions in the project tree.")
    }

    // MARK: - Labels

    func testALabelIsShownOnItsSession() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA), snapshot("b", project: harness.projectB)]
        try labelMod("roles", """
          $.session.label("a", { text: "orchestrator", tone: "attention" })
          $.session.label("b", { text: "tutor", color: "#2a9d8f" })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "roles")?.state, .on)
        XCTAssertEqual(host.labels(forSession: "a"), [ModSessionLabel(mod: user("roles"), badge: ModBadge(text: "orchestrator", tone: .attention))])
        XCTAssertEqual(host.labels(forSession: "b"), [ModSessionLabel(mod: user("roles"), badge: ModBadge(text: "tutor", color: teal))])
        XCTAssertEqual(host.labels(forSession: "c"), [])
    }

    func testLabellingAgainReplacesTheModsLabelAndUnlabelRemovesIt() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", permissions: ["sessions:label", "commands"], """
          $.session.label("a", { text: "first" })
          $.session.label("a", { text: "second", tone: "success" })
          $.command.add({ id: "clear", title: "Clear", run: () => $.session.unlabel("a") })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.labels(forSession: "a"), [ModSessionLabel(mod: user("roles"), badge: ModBadge(text: "second", tone: .success))])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(host.labels(forSession: "a"), [])
        XCTAssertEqual(host.sessionLabels, [:])
    }

    func testUnlabellingASessionTheModNeverLabelledIsFine() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", #"  attempt(() => $.session.unlabel("a"))"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(said(host, "roles"), ["ok"])
    }

    func testEachModHasItsOwnLabelOnASessionInModOrder() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("beta", #"  $.session.label("a", { text: "from beta" })"#)
        try labelMod("alpha", #"  $.session.label("a", { text: "from alpha" })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.labels(forSession: "a").map(\.badge.text), ["from alpha", "from beta"])
    }

    // MARK: - Unknown sessions

    func testAnUnknownSessionThrows() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", """
          attempt(() => $.session.label("nope", { text: "x" }))
          attempt(() => $.session.unlabel("nope"))
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(said(host, "roles"), [#"refused: $.session.label: no session "nope""#, #"refused: $.session.unlabel: no session "nope""#])
        XCTAssertEqual(host.sessionLabels, [:])
    }

    func testARepoModLabelsOnlyItsOwnProjectsSessions() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA), snapshot("b", project: harness.projectB)]
        try labelMod("roles", in: harness.repoMods(harness.projectA), """
          attempt(() => $.session.label("a", { text: "mine" }))
          attempt(() => $.session.label("b", { text: "theirs" }))
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(said(host, "roles"), ["ok", #"refused: $.session.label: no session "b" in this project"#])
        XCTAssertEqual(host.labels(forSession: "a").map(\.badge.text), ["mine"])
        XCTAssertEqual(host.labels(forSession: "b"), [])
    }

    // MARK: - Bad labels fail loud

    func testABadLabelIsAnErrorTheModSees() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", """
          attempt(() => $.session.label("a", { text: "x", color: "teal" }))
          attempt(() => $.session.label("a", { text: "x", color: "#2a9d8" }))
          attempt(() => $.session.label("a", { text: "x", tone: "loud" }))
          attempt(() => $.session.label("a", { text: "" }))
          attempt(() => $.session.label("a", { text: "\(String(repeating: "y", count: 25))" }))
          attempt(() => $.session.label("a", { tone: "error" } as any))
          attempt(() => $.session.label("a", { text: "x", size: 3 } as any))
          attempt(() => $.session.label("a", "x" as any))
          attempt(() => ($.session.label as any)(undefined, { text: "x" }))
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(said(host, "roles"), [
            ##"refused: $.session.label color must be "#RRGGBB", six hex digits, not "teal""##,
            ##"refused: $.session.label color must be "#RRGGBB", six hex digits, not "#2a9d8""##,
            "refused: $.session.label tone must be one of primary, secondary, tertiary, attention, error, success, working",
            "refused: $.session.label text must not be empty",
            "refused: $.session.label text is 25 characters, over the 24 limit",
            "refused: $.session.label needs text, a string",
            #"refused: $.session.label has no field "size" (it has text, tone, color)"#,
            "refused: $.session.label needs an object { text, tone?, color? }",
            "refused: $.session.label needs a session id",
        ])
        XCTAssertEqual(host.sessionLabels, [:], "nothing half-made is shown")
    }

    func testLabellingIsNotAllowedInARender() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", permissions: ["sessions:label", "tab"], """
          $.tab.add("x", "X", () => { $.session.label("a", { text: "x" }); return [] })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "roles")?.state, .error)
        XCTAssertTrue(status(host, "roles")?.lastError?.contains("a render must be pure: $.session.label is not allowed inside it") == true,
                      status(host, "roles")?.lastError ?? "no error")
    }

    // MARK: - Labels belong to the mod

    func testLabelsGoAwayWhenTheModIsTurnedOff() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", #"  $.session.label("a", { text: "tutor" })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(host.labels(forSession: "a").count, 1)
        await host.setEnabled(user("roles"), false)
        XCTAssertEqual(host.sessionLabels, [:])
        await host.setEnabled(user("roles"), true)
        XCTAssertEqual(host.labels(forSession: "a").map(\.badge.text), ["tutor"], "set again by register on load")
    }

    func testLabelsGoAwayWhenTheModReloads() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", permissions: ["sessions:label", "commands"], """
          $.command.add({ id: "tag", title: "Tag", run: () => $.session.label("a", { text: "tutor" }) })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(host.labels(forSession: "a").count, 1)
        try labelMod("roles", permissions: ["sessions:label", "commands"], """
          $.command.add({ id: "tag2", title: "Tag", run: () => $.session.label("a", { text: "tutor" }) })
        """)
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(status(host, "roles")?.state, .on)
        XCTAssertEqual(host.sessionLabels, [:])
    }

    func testLabelsGoAwayWhenTheModFails() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        try labelMod("roles", permissions: ["sessions:label", "commands"], """
          $.session.label("a", { text: "tutor" })
          $.command.add({ id: "boom", title: "Boom", run: () => { throw new Error("kaput") } })
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(status(host, "roles")?.state, .error)
        XCTAssertEqual(host.sessionLabels, [:])
    }

    func testADeclinedRepoModLabelsNothing() async throws {
        harness.sessions = [snapshot("a", project: harness.projectA)]
        harness.trustAnswer = false
        try labelMod("roles", in: harness.repoMods(harness.projectA), #"  $.session.label("a", { text: "tutor" })"#)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(status(host, "roles")?.state, .declined)
        XCTAssertEqual(host.sessionLabels, [:])
    }

    // MARK: - What a row shows

    func testARowShowsTwoLabelsAndCountsTheRest() {
        let labels = ["a", "b", "c", "d"].map { ModSessionLabel(mod: user($0), badge: ModBadge(text: $0)) }
        XCTAssertEqual(ModSessionLabel.shown(labels).visible.map(\.badge.text), ["a", "b"])
        XCTAssertEqual(ModSessionLabel.shown(labels).more, 2)
        XCTAssertEqual(ModSessionLabel.shown(Array(labels.prefix(2))).more, 0)
        XCTAssertEqual(ModSessionLabel.shown([]).visible, [])
    }
}
