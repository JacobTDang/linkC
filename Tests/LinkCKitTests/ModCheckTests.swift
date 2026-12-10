import XCTest
@testable import LinkCKit

/// `linkc mod check`: a mod folder loaded the way linkC loads it, in a host of its own, and what that says.
@MainActor
final class ModCheckTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    // MARK: - A mod that works

    func testAGoodModPassesAndSaysWhatItAdded() async throws {
        let folder = try harness.writeMod("hello", permissions: ["tab", "commands"], index: """
        export function register($: LinkC): void {
          $.tab.add("main", "Hello", () => [$.ui.Text({ text: "hi" })])
          $.command.add({ id: "go", title: "Go", run() {} })
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, [])
        XCTAssertTrue(report.isOK)
        XCTAssertEqual(report.summary, "ok hello 1.0.0: 1 surface(s), 1 command(s)")
    }

    func testEveryKindOfSurfaceIsCounted() async throws {
        let folder = try harness.writeMod("all-four", permissions: ["tab", "inspector", "sidebar", "bar"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Text({ text: "t" })])
          $.inspector.section("i", "I", () => [$.ui.Text({ text: "i" })])
          $.sidebar.section("s", "S", () => [$.ui.Text({ text: "s" })])
          $.bar.widget("b", () => [$.ui.Text({ text: "b" })])
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.summary, "ok all-four 1.0.0: 4 surface(s), 0 command(s)")
    }

    func testARenderThatThrowsIsAnError() async throws {
        let folder = try harness.writeMod("drawn", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => { throw new Error("render ran") })
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod drawn: render ran (index.ts:2)"])
    }

    func testAVideoIsCheckedLikeAnyElement() async throws {
        let good = try harness.writeMod("player", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Video({ path: "clip.mp4", maxHeight: 12 })])
        }
        """)
        let passed = await ModCheck.run(folder: good)
        XCTAssertEqual(passed.errors, [], "a missing file shows its reason in place; it is not an error")
        XCTAssertEqual(passed.summary, "ok player 1.0.0: 1 surface(s), 0 command(s)")

        let bad = try harness.writeMod("looper", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Video({ path: "clip.mp4", autoplay: false } as any)])
        }
        """)
        let failed = await ModCheck.run(folder: bad)
        XCTAssertEqual(failed.errors.count, 1)
        XCTAssertTrue(failed.errors.first?.contains(#"Video has no field "autoplay" (it has the fields path, maxHeight)"#) == true,
                      failed.errors.first ?? "")
    }

    func testAnAudioPlayerIsCheckedLikeAnyElement() async throws {
        let good = try harness.writeMod("listener", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Audio({ path: "line.mp3", title: "line 1" })])
        }
        """)
        let passed = await ModCheck.run(folder: good)
        XCTAssertEqual(passed.errors, [])
        let bad = try harness.writeMod("shouter", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Audio({ path: "line.mp3", loop: true } as any)])
        }
        """)
        let failed = await ModCheck.run(folder: bad)
        XCTAssertTrue(failed.errors.first?.contains(#"Audio has no field "loop" (it has the fields path, title)"#) == true,
                      failed.errors.first ?? "")
    }

    // MARK: - A mod that does not

    func testAThrowInRegisterNamesTheFileAndLine() async throws {
        let folder = try harness.writeMod("boom", index: """
        export function register($: LinkC): void {
          throw new Error("no good")
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod boom: no good (index.ts:2)"])
        XCTAssertFalse(report.isOK)
        XCTAssertNil(report.summary)
    }

    func testASyntaxErrorNamesTheLine() async throws {
        let folder = try harness.writeMod("syntax", index: "export function register($: LinkC): void {\n  const = 5\n}")
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors.count, 1)
        XCTAssertTrue(report.errors[0].hasPrefix("mod syntax: "), report.errors[0])
        XCTAssertTrue(report.errors[0].hasSuffix("(index.ts:2)"), report.errors[0])
    }

    func testAnErrorInAnImportedFileNamesThatFile() async throws {
        let folder = try harness.writeMod("imports", index: """
        import { go } from "./lib/go"
        export function register($: LinkC): void { go() }
        """, files: ["lib/go.ts": "export function go(): void {\n  throw new Error(\"deep\")\n}\n"])
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod imports: deep (lib/go.ts:2)"])
    }

    func testAPermissionTheModDoesNotDeclareIsAnError() async throws {
        let folder = try harness.writeMod("shy", index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [])
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, [#"mod shy: permission "tab" not declared in mod.json (index.ts:2)"#])
    }

    func testARenderThatReturnsNoElementsIsAnError() async throws {
        let folder = try harness.writeMod("junk", permissions: ["tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => "not elements" as any)
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors.count, 1)
        XCTAssertTrue(report.errors[0].hasPrefix(#"mod junk: tab "t": a render must return an array of elements"#), report.errors[0])
    }

    func testAnUnregisterThatThrowsIsAnError() async throws {
        let folder = try harness.writeMod("messy", index: """
        export function register($: LinkC): void {}
        export function unregister(): void {
          throw new Error("could not clean up")
        }
        """)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod messy: could not clean up (index.ts:3)"])
    }

    func testAModWithoutRegisterIsAnError() async throws {
        let folder = try harness.writeMod("empty", index: "export const x = 1")
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod empty: index.ts must export a function named register (index.ts)"])
    }

    // MARK: - A folder that is not a mod

    func testAFolderThatIsNotThereIsAnError() async {
        let missing = harness.root.appendingPathComponent("nowhere")
        let report = await ModCheck.run(folder: missing)
        XCTAssertEqual(report.errors, ["no folder at \(missing.path)"])
    }

    func testAFileIsNotAModFolder() async throws {
        let file = harness.root.appendingPathComponent("loose.txt")
        try Data("x".utf8).write(to: file)
        let report = await ModCheck.run(folder: file)
        XCTAssertEqual(report.errors, ["\(file.path) is a file, not a mod folder"])
    }

    func testAFolderWithoutAManifestIsAnError() async throws {
        let folder = harness.userMods.appendingPathComponent("bare")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, ["mod bare: mod.json not found (mod.json)"])
    }

    func testABrokenManifestIsAnError() async throws {
        let folder = try harness.writeMod("odd", manifest: #"{ "name": "odd", "version": "1.0.0", "permissions": ["teleport"] }"#, index: "")
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, [#"mod odd: unknown permission "teleport" (mod.json)"#])
    }

    func testANameThatIsNotTheFoldersIsAnError() async throws {
        let folder = try harness.writeMod("one", manifest: #"{ "name": "two", "version": "1.0.0" }"#, index: "")
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, [#"mod one: name "two" must match its folder name "one" (mod.json)"#])
    }

    // MARK: - Scope

    func testAFolderUnderAProjectsLinkcModsIsThatProjectsRepoMod() async throws {
        try Data("from the project".utf8).write(to: URL(fileURLWithPath: harness.projectA).appendingPathComponent("note.txt"))
        let source = """
        export function register($: LinkC): void {
          $.tab.add("t", "T", () => [$.ui.Text({ text: $.fs.read("note.txt") })])
        }
        """
        let repo = try harness.writeMod("reader", in: harness.repoMods(harness.projectA), permissions: ["tab", "fs:read"], index: source)
        let repoReport = await ModCheck.run(folder: repo)
        XCTAssertEqual(repoReport.errors, [], "a repo mod reads its project")
        XCTAssertEqual(repoReport.summary, "ok reader 1.0.0: 1 surface(s), 0 command(s)")

        let user = try harness.writeMod("reader", permissions: ["tab", "fs:read"], index: source)
        let userReport = await ModCheck.run(folder: user)
        XCTAssertEqual(userReport.errors.count, 1, "a user mod sees only its own folder")
        XCTAssertTrue(userReport.errors[0].contains(#"no such file "note.txt""#), userReport.errors[0])
    }

    func testARepoModRunsWithNoTrustPromptAndItsAnswerGoesOnlyToTheStoreItIsGiven() async throws {
        let repo = try harness.writeMod("quiet", in: harness.repoMods(harness.projectA), permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.started", () => {}) }
        """)
        let given = InMemoryUserDefaults()
        let report = await ModCheck.run(folder: repo, scratchRoot: scratchRoot, trustDefaults: given)
        XCTAssertEqual(report.errors, [])
        let saved = given.data(forKey: ModTrustStore.key).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(saved.contains("quiet"), "the answer went to the store the check was given: \(saved)")
        XCTAssertNil(harness.defaults.data(forKey: ModTrustStore.key), "and to no other")
    }

    func testARelativePathIsTheCurrentFolders() async throws {
        let folder = try harness.writeMod("here", index: "export function register($: LinkC): void {}")
        let report = await ModCheck.run(folder: URL(fileURLWithPath: folder.path + "/../here/."))
        XCTAssertEqual(report.summary, "ok here 1.0.0: 0 surface(s), 0 command(s)")
    }

    // MARK: - It touches nothing of the user's

    func testEverythingItWritesIsUnderTheScratchRootItIsGiven() async throws {
        let name = "check-isolation"
        let folder = try harness.writeMod(name, permissions: ["data", "tab"], index: """
        export function register($: LinkC): void {
          $.store.set("k", 1)
          $.data.latest()
          $.tab.add("t", "T", () => [$.ui.Text({ text: "x" })])
        }
        """)
        let report = await ModCheck.run(folder: folder, scratchRoot: scratchRoot, trustDefaults: InMemoryUserDefaults())
        XCTAssertEqual(report.errors, [])

        let id = ModID(scope: .user, name: name)
        let posts = ModPostLocation(root: scratchRoot.appendingPathComponent("mod-posts"))
        let written = [
            ModStore.file(in: scratchRoot.appendingPathComponent("mod-store"), for: id),
            posts.folder(for: id),
            posts.modsFile,
        ]
        for url in written {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "nothing at \(url.path)")
        }
        XCTAssertEqual(try contents(of: scratchRoot), ["mod-posts", "mod-store"], "and nothing else, anywhere else, is its doing")
    }

    func testAScratchRootItIsGivenIsLeftForTheCallerToRemove() async throws {
        let folder = try harness.writeMod("kept", index: "export function register($: LinkC): void {}")
        _ = await ModCheck.run(folder: folder, scratchRoot: scratchRoot, trustDefaults: InMemoryUserDefaults())
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratchRoot.path))
    }

    func testItLeavesNoScratchFolderBehind() async throws {
        let before = scratchFolders()
        let folder = try harness.writeMod("tidy", index: "export function register($: LinkC): void {}")
        _ = await ModCheck.run(folder: folder)
        XCTAssertEqual(scratchFolders().subtracting(before), [])
    }

    private var scratchRoot: URL { harness.root.appendingPathComponent("scratch", isDirectory: true) }

    private func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func scratchFolders() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return Set(names.filter { $0.hasPrefix("linkc-mod-check-") })
    }
}
