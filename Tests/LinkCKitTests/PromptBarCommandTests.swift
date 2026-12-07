import XCTest
@testable import LinkCKit

/// A prompt that starts with `>` lists mod commands instead of picking an agent for a task.
@MainActor
final class PromptBarCommandTests: XCTestCase {
    private let sounds = ModID(scope: .user, name: "session-sounds")
    private let progress = ModID(scope: .repo(project: "/work/repo"), name: "progress")

    private final class Ran {
        var commands: [ModCommandInfo] = []
        var projects: [String?] = []
        var opened = 0
    }

    private func makeBar(commands: [ModCommandInfo], ran: Ran = Ran(), folder: String? = "/work/repo") -> PromptBar {
        let services = PromptBar.Services(
            folder: { folder },
            settings: { .seededOnFlash },
            inputs: { _ in RouteInputs(isInstalled: { _ in true }, liveLimits: { _ in [] }, usageReaders: [:], agentsOpen: { ([], nil) }) },
            readLists: TestModelLists.none,
            listFolder: { _, _ in [] },
            open: { _ in
                ran.opened += 1
                return "S"
            },
            commands: { project in
                ran.projects.append(project)
                return commands
            },
            runCommand: { ran.commands.append($0) })
        return PromptBar(services: services, clock: ManualClock(), debounce: .milliseconds(250))
    }

    private func command(_ mod: ModID, _ id: String, _ title: String, shortcut: String? = nil) -> ModCommandInfo {
        ModCommandInfo(mod: mod, id: id, title: title, shortcut: shortcut.map { try! ModShortcut.parse($0) })
    }

    private func picked(_ bar: PromptBar, file: StaticString = #filePath, line: UInt = #line) -> PromptBarCommandPick? {
        guard case .command(let pick) = bar.line else {
            XCTFail("expected a command, the line is \(bar.line)", file: file, line: line)
            return nil
        }
        return pick
    }

    func testAGreaterThanSignListsTheCommandsAndShowsTheFirst() {
        let bar = makeBar(commands: [command(sounds, "play", "Play a sound", shortcut: "opt+shift+p"), command(progress, "open", "Open progress")])
        bar.text = ">"
        let pick = picked(bar)
        XCTAssertEqual(pick?.command.id, "play")
        XCTAssertEqual(pick?.position, 1)
        XCTAssertEqual(pick?.count, 2)
        XCTAssertEqual(bar.line.text, "→ Play a sound — session-sounds ⌥⇧P · 1/2, Tab for next")
    }

    func testTypingFiltersByTitleOrModName() {
        let bar = makeBar(commands: [command(sounds, "play", "Play a sound"), command(progress, "open", "Open progress")])
        bar.text = ">PROG"
        XCTAssertEqual(picked(bar)?.command.id, "open")
        XCTAssertEqual(picked(bar)?.count, 1)
        XCTAssertEqual(bar.line.text, "→ Open progress — progress")
        bar.text = "> sounds"
        XCTAssertEqual(picked(bar)?.command.id, "play", "the mod's name matches too")
    }

    func testTabMovesThroughTheMatchesAndWraps() {
        let bar = makeBar(commands: [command(sounds, "a", "Alpha"), command(sounds, "b", "Beta"), command(sounds, "c", "Gamma")])
        bar.text = ">"
        XCTAssertNotNil(bar.cycleAgent())
        XCTAssertEqual(picked(bar)?.command.id, "b")
        XCTAssertNotNil(bar.cycleAgent())
        XCTAssertNotNil(bar.cycleAgent())
        XCTAssertEqual(picked(bar)?.command.id, "a", "wraps")
        XCTAssertNotNil(bar.cycleAgent(backward: true))
        XCTAssertEqual(picked(bar)?.command.id, "c")
    }

    func testTypingMoreStartsAgainAtTheFirstMatch() {
        let bar = makeBar(commands: [command(sounds, "a", "Alpha"), command(sounds, "b", "Alps")])
        bar.text = ">"
        bar.cycleAgent()
        XCTAssertEqual(picked(bar)?.command.id, "b")
        bar.text = ">al"
        XCTAssertEqual(picked(bar)?.command.id, "a")
    }

    func testEnterRunsTheCommandOnTheLineAndOpensNothing() {
        let ran = Ran()
        let bar = makeBar(commands: [command(sounds, "a", "Alpha"), command(sounds, "b", "Beta")], ran: ran)
        bar.text = ">"
        bar.cycleAgent()
        XCTAssertNotNil(bar.submit())
        XCTAssertEqual(ran.commands.map(\.id), ["b"])
        XCTAssertEqual(ran.opened, 0)
        XCTAssertEqual(bar.text, "")
        XCTAssertEqual(bar.line, .opened("Ran Beta — session-sounds"))
    }

    func testTheCommandsOnOfferAreThoseOfTheProjectOnScreen() {
        let ran = Ran()
        let bar = makeBar(commands: [command(sounds, "a", "Alpha")], ran: ran, folder: "/work/repo")
        bar.text = ">"
        XCTAssertEqual(ran.projects.last ?? nil, "/work/repo")
    }

    func testNothingToRunIsSaidPlainly() {
        let none = makeBar(commands: [])
        none.text = ">"
        XCTAssertEqual(none.line, .error("No mod commands: a mod adds one with $.command.add."))

        let nomatch = makeBar(commands: [command(sounds, "a", "Alpha")])
        nomatch.text = ">zzz"
        XCTAssertEqual(nomatch.line, .error(#"No mod command matches "zzz"."#))
        XCTAssertNil(nomatch.submit(), "Enter has nothing to run")
    }

    func testEscapeEmptiesTheBarAndAnOrdinaryTaskStillRoutes() async {
        let bar = makeBar(commands: [command(sounds, "a", "Alpha")])
        bar.text = ">"
        bar.clear()
        XCTAssertEqual(bar.text, "")
        XCTAssertEqual(bar.line, .idle)
        bar.text = "add a > b"   // a > inside a task is only text
        XCTAssertEqual(bar.line, .idle, "a task is previewed after its debounce, not as a command")
    }

    func testTheCommandLineKeepsTheOneLineHeight() {
        // The height test in PromptBarPreviewLineTests lists the other lines; this is the new one.
        let pick = PromptBarCommandPick(command: command(sounds, "a", "Alpha"), position: 1, count: 2)
        XCTAssertEqual(PromptBarLine.command(pick).text, "→ Alpha — session-sounds · 1/2, Tab for next")
    }
}
