import XCTest
@testable import LinkCKit

/// `linkc mod new <name> [--repo]`: the folder a new mod starts as.
@MainActor
final class ModScaffoldTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!
    nonisolated(unsafe) private var userMods: URL!
    /// A folder that is not in a git repository.
    nonisolated(unsafe) private var plain: URL!
    /// A git repository with a folder below its top.
    nonisolated(unsafe) private var repo: URL!
    nonisolated(unsafe) private var below: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-scaffold-\(UUID().uuidString)", isDirectory: true)
        userMods = root.appendingPathComponent("support/mods", isDirectory: true)
        plain = root.appendingPathComponent("plain", isDirectory: true)
        repo = root.appendingPathComponent("repo", isDirectory: true)
        below = repo.appendingPathComponent("src/deep", isDirectory: true)
        for folder in [plain!, below!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try runGit(["init", "-q"], in: repo)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func file(_ folder: URL, _ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    private func refusal(name: String, repo: Bool = false, in directory: URL? = nil) -> String? {
        do {
            _ = try ModScaffold.create(name: name, repo: repo, currentDirectory: (directory ?? plain).path, userMods: userMods)
            return nil
        } catch let refusal as ModScaffold.Refusal {
            return refusal.description
        } catch {
            return "unexpected \(error)"
        }
    }

    // MARK: - Where it goes

    func testAUserModGoesInTheUserModsFolder() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        XCTAssertEqual(folder.path, userMods.appendingPathComponent("hello").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("mod.json").path))
    }

    func testTheDefaultUserFolderIsLinkCsOwn() {
        XCTAssertTrue(ModLoader.defaultUserModsDirectory.path.hasSuffix("Library/Application Support/linkC/mods"))
    }

    func testARepoModGoesInTheGitTopLevelWhateverFolderYouAreIn() throws {
        let folder = try ModScaffold.create(name: "hello", repo: true, currentDirectory: below.path, userMods: userMods)
        XCTAssertEqual(ProjectPath.canonical(folder.path), ProjectPath.canonical(repo.appendingPathComponent(".linkc/mods/hello").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: userMods.appendingPathComponent("hello").path))
    }

    func testARepoModOutsideGitGoesInTheCurrentFolder() throws {
        let folder = try ModScaffold.create(name: "hello", repo: true, currentDirectory: plain.path, userMods: userMods)
        XCTAssertEqual(folder.path, plain.appendingPathComponent(".linkc/mods/hello").path)
    }

    func testAMissingUserModsFolderIsMade() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: userMods.path))
        _ = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        XCTAssertTrue(FileManager.default.fileExists(atPath: userMods.path))
    }

    // MARK: - What is in it

    func testTheFilesAreTheFourAMod() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, ["index.ts", "linkc.d.ts", "mod.json", "tsconfig.json"])
    }

    func testTheManifestIsAValidOneAskingForATab() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        let manifest = try ModManifest.parse(Data(contentsOf: folder.appendingPathComponent("mod.json")), folderName: "hello")
        XCTAssertEqual(manifest.name, "hello")
        XCTAssertEqual(manifest.version, "0.1.0")
        XCTAssertFalse(manifest.description?.isEmpty ?? true)
        XCTAssertEqual(manifest.permissions, [.tab])
    }

    func testTheIndexShowsOneTabWithAHeadingAndALineOfText() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        let index = try file(folder, "index.ts")
        XCTAssertTrue(index.contains("export function register($: LinkC): void"), index)
        XCTAssertEqual(index.components(separatedBy: "$.tab.add(").count - 1, 1, "one tab")
        XCTAssertTrue(index.contains("bold: true"), "a heading")
        XCTAssertGreaterThanOrEqual(index.components(separatedBy: "$.ui.Text(").count - 1, 2, "a heading and a line of text")
    }

    func testTheTypesAreTheOnesLinkCShips() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        XCTAssertEqual(try file(folder, "linkc.d.ts"), try ModResources.linkcTypes())
    }

    func testTheTsconfigIsStrictNoEmitES2020OverTheFilesHere() throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("tsconfig.json"))) as? [String: Any])
        let options = try XCTUnwrap(object["compilerOptions"] as? [String: Any])
        XCTAssertEqual(options["strict"] as? Bool, true)
        XCTAssertEqual(options["noEmit"] as? Bool, true)
        XCTAssertEqual(options["target"] as? String, "ES2020")
        XCTAssertEqual(object["include"] as? [String], ["*.ts"])
    }

    func testANewUserModPassesTheCheck() async throws {
        let folder = try ModScaffold.create(name: "hello", repo: false, currentDirectory: plain.path, userMods: userMods)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.summary, "ok hello 0.1.0: 1 surface(s), 0 command(s)")
    }

    func testANewRepoModPassesTheCheck() async throws {
        let folder = try ModScaffold.create(name: "hello", repo: true, currentDirectory: below.path, userMods: userMods)
        let report = await ModCheck.run(folder: folder)
        XCTAssertEqual(report.summary, "ok hello 0.1.0: 1 surface(s), 0 command(s)", report.errors.joined(separator: "\n"))
    }

    // MARK: - What it refuses

    func testABadNameIsRefusedWithTheManifestsOwnMessage() throws {
        for name in ["Hello", "-hello", "hello world", "hello.mod", "../escape", "a/b", "héllo", ""] {
            let message = try XCTUnwrap(refusal(name: name), "\(name) was not refused")
            XCTAssertEqual(message, ModManifest.invalidNameMessage(name))
            XCTAssertEqual(message, #"name "\#(name)" must be lowercase letters, digits and "-", and not start with "-""#)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: userMods.path), "nothing was made")
    }

    func testTheManifestParserSaysTheSameThing() throws {
        let data = Data(#"{ "name": "Hello", "version": "1.0.0" }"#.utf8)
        XCTAssertThrowsError(try ModManifest.parse(data, folderName: "Hello")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, ModManifest.invalidNameMessage("Hello"))
        }
    }

    func testAFolderThatIsThereIsRefusedAndLeftAlone() throws {
        let folder = userMods.appendingPathComponent("taken")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("index.ts"))
        XCTAssertEqual(refusal(name: "taken"), "\(folder.path) already exists")
        XCTAssertEqual(try file(folder, "index.ts"), "mine")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["index.ts"])
    }

    func testAFileOfThatNameIsRefusedToo() throws {
        try FileManager.default.createDirectory(at: userMods, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: userMods.appendingPathComponent("taken"))
        XCTAssertEqual(refusal(name: "taken"), "\(userMods.appendingPathComponent("taken").path) already exists")
    }

    func testARepoFolderThatIsThereIsRefused() throws {
        _ = try ModScaffold.create(name: "twice", repo: true, currentDirectory: below.path, userMods: userMods)
        XCTAssertNotNil(refusal(name: "twice", repo: true, in: below))
    }

    func testAFolderThatAppearsWhileItIsBeingMadeIsRefusedAndLeftAlone() throws {
        let folder = userMods.appendingPathComponent("racing")
        XCTAssertThrowsError(try ModScaffold.create(
            name: "racing", repo: false, currentDirectory: plain.path, userMods: userMods,
            beforeFolder: {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? Data("mine".utf8).write(to: folder.appendingPathComponent("index.ts"))
            }, afterFolder: { _ in })
        ) { error in
            XCTAssertEqual((error as? ModScaffold.Refusal)?.description, "\(folder.path) already exists")
        }
        XCTAssertEqual(try file(folder, "index.ts"), "mine")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["index.ts"])
    }

    func testAFileThatCannotBeWrittenLeavesNoFolderOfTheOnesItMade() throws {
        let folder = userMods.appendingPathComponent("broken")
        XCTAssertThrowsError(try ModScaffold.create(
            name: "broken", repo: false, currentDirectory: plain.path, userMods: userMods,
            beforeFolder: {},
            afterFolder: { made in
                // Something in the way of the third file.
                try? FileManager.default.createDirectory(at: made.appendingPathComponent("linkc.d.ts"), withIntermediateDirectories: true)
            })
        ) { error in
            let message = (error as? ModScaffold.Refusal)?.description ?? "\(error)"
            XCTAssertTrue(message.hasPrefix("could not make \(folder.path): "), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a half-made mod is not left")
        XCTAssertTrue(FileManager.default.fileExists(atPath: userMods.path), "the mods folder it was made in is not its to remove")
    }

    func testAFolderThatCannotBeMadeIsRefusedNamingIt() throws {
        // A file where the mods folder must be.
        try FileManager.default.createDirectory(at: userMods.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: userMods)
        let message = refusal(name: "hello")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains(userMods.path) ?? false, message ?? "")
    }
}
