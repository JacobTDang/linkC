import XCTest
@testable import LinkCKit

/// The example mods in `mods-examples/`: they load, they do what their README says, and their copy of the
/// types is the one linkC ships.
@MainActor
final class ModExamplesTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private static let examples = ["session-sounds", "progress"]

    /// `mods-examples/` in the checkout this test was built from.
    private var examplesRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("mods-examples", isDirectory: true)
    }

    private func example(_ name: String) -> URL { examplesRoot.appendingPathComponent(name, isDirectory: true) }

    /// A copy in the user mods folder of the harness's host: what a user does with the README's first step.
    private func install(_ name: String) throws {
        try FileManager.default.copyItem(at: example(name), to: harness.userMods.appendingPathComponent(name))
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    // MARK: - What is in them

    func testEachExampleHasItsFiles() {
        for name in Self.examples {
            for file in ["mod.json", "index.ts", "linkc.d.ts", "tsconfig.json", "README.md"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: example(name).appendingPathComponent(file).path), "\(name)/\(file)")
            }
        }
    }

    func testEachExamplesTypesAreTheOnesLinkCShips() throws {
        let shipped = try ModResources.linkcTypes()
        for name in Self.examples {
            XCTAssertEqual(try String(contentsOf: example(name).appendingPathComponent("linkc.d.ts"), encoding: .utf8), shipped, name)
        }
    }

    func testEachExamplesTsconfigIsTheOneModNewWrites() throws {
        let made = try ModScaffold.create(name: "scratch", repo: false, currentDirectory: harness.root.path, userMods: harness.userMods)
        let written = try String(contentsOf: made.appendingPathComponent("tsconfig.json"), encoding: .utf8)
        for name in Self.examples {
            XCTAssertEqual(try String(contentsOf: example(name).appendingPathComponent("tsconfig.json"), encoding: .utf8), written, name)
        }
    }

    func testNoExampleNamesAnythingItShouldNot() throws {
        for name in Self.examples {
            let folder = example(name)
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8).lowercased()
                XCTAssertFalse(text.contains("claude") || text.contains("anthropic"), "\(name)/\(file)")
            }
        }
    }

    // MARK: - The check

    func testTheCheckPassesOnBothExamples() async {
        let sounds = await ModCheck.run(folder: example("session-sounds"))
        XCTAssertEqual(sounds.errors, [])
        XCTAssertEqual(sounds.summary, "ok session-sounds 1.0.0: 0 surface(s), 0 command(s)")

        let progress = await ModCheck.run(folder: example("progress"))
        XCTAssertEqual(progress.errors, [])
        XCTAssertEqual(progress.summary, "ok progress 1.0.0: 1 surface(s), 0 command(s)")
    }

    func testTheCheckPassesWhenTheExamplesAreRepoMods() async throws {
        for name in Self.examples {
            let repoMods = harness.repoMods(harness.projectA)
            try FileManager.default.createDirectory(at: repoMods, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: example(name), to: repoMods.appendingPathComponent(name))
            let report = await ModCheck.run(folder: repoMods.appendingPathComponent(name))
            XCTAssertEqual(report.errors, [], name)
        }
    }

    // MARK: - session-sounds

    func testSessionSoundsPlaysGlassWhenASessionWaitsAndBassoOnALimit() async throws {
        try install("session-sounds")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "session-sounds")?.state, .on, status(host, "session-sounds")?.lastError ?? "")

        await host.deliver(ModEvent(name: .sessionWaiting, project: nil, payload: .object(["id": .string("S1")])))
        XCTAssertEqual(harness.played, ["Glass"])
        await host.deliver(ModEvent(name: .limitHit, project: nil, payload: .object(["agent": .string("codex")])))
        XCTAssertEqual(harness.played, ["Glass", "Basso"])
        await host.deliver(ModEvent(name: .sessionWorking, project: nil, payload: .object([:])))
        await host.deliver(ModEvent(name: .sessionIdle, project: nil, payload: .object([:])))
        XCTAssertEqual(harness.played, ["Glass", "Basso"], "only those two")
        XCTAssertEqual(status(host, "session-sounds")?.state, .on)
    }

    // MARK: - progress

    private let progress = ModID(scope: .user, name: "progress")

    private func elements(_ host: ModHost) -> [ModElement] {
        host.surfaces(.tab, project: nil).first { $0.mod == progress }?.elements ?? []
    }

    private func post(_ data: JSONValue, image: URL? = nil) throws {
        _ = try harness.postWriter.post(to: progress, data: data, image: image, from: ModPost.Sender(agent: "codex", sessionId: "S-1"))
        harness.firePosts(progress)
    }

    func testProgressWaitsForTheFirstPost() async throws {
        try install("progress")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(elements(host), [.text("waiting for the agent's first post", tone: .tertiary, bold: false)])
    }

    func testProgressShowsTheStepTheMeterAndThePicture() async throws {
        try install("progress")
        let image = harness.root.appendingPathComponent("sheet.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]).write(to: image)
        let host = try harness.makeHost()
        await host.start(projects: [])

        try post(.object(["step": .string("retest boo-louder"), "pct": .double(0.4)]), image: image)
        await harness.settle("no step drawn") { self.elements(host).count == 3 }
        let drawn = elements(host)
        XCTAssertEqual(drawn[0], .text("retest boo-louder", tone: .primary, bold: true))
        XCTAssertEqual(drawn[1], .meter(label: "progress", value: 0.4, detail: "40%"))
        guard case .image(let path, let maxHeight, _) = drawn[2] else { return XCTFail("no picture: \(drawn)") }
        XCTAssertEqual(maxHeight, 12)
        XCTAssertTrue(path.hasPrefix(harness.postFolder(progress).path), path)
        XCTAssertEqual(status(host, "progress")?.state, .on)
    }

    func testProgressLeavesOutWhatThePostLacksAndRedrawsOnTheNextPost() async throws {
        try install("progress")
        let host = try harness.makeHost()
        await host.start(projects: [])

        try post(.object(["step": .string("one")]))
        await harness.settle { self.elements(host) == [.text("one", tone: .primary, bold: true)] }
        try post(.object(["pct": .int(1)]))
        await harness.settle { self.elements(host) == [.meter(label: "progress", value: 1, detail: "100%")] }
    }

    func testProgressSurvivesPostsThatAreNotWhatItExpects() async throws {
        try install("progress")
        let host = try harness.makeHost()
        await host.start(projects: [])

        try post(.string("just text"))
        await harness.settle { self.elements(host) == [.text("the latest post has no step, pct or image", tone: .attention, bold: false)] }
        try post(.object(["step": .int(5), "pct": .double(1.5)]))
        await harness.settle { self.elements(host) == [.text("pct is 1.5: it must be from 0 to 1", tone: .error, bold: false)] }
        XCTAssertEqual(status(host, "progress")?.state, .on, "a bad post is shown, not fatal")
    }

    func testProgressDrawsTheLatestPostAtOnceWhenItReloads() async throws {
        try install("progress")
        let host = try harness.makeHost()
        await host.start(projects: [])
        try post(.object(["step": .string("before reload")]))
        await harness.settle { self.elements(host) == [.text("before reload", tone: .primary, bold: true)] }

        let index = harness.userMods.appendingPathComponent("progress/index.ts")
        try Data((try String(contentsOf: index, encoding: .utf8) + "\n").utf8).write(to: index)
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(elements(host), [.text("before reload", tone: .primary, bold: true)])
    }
}
