import XCTest
@testable import LinkCKit

/// `linkc mod ...`: the arguments, and what each command prints and exits with.
@MainActor
final class ModCommandTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!
    nonisolated(unsafe) private var userMods: URL!
    nonisolated(unsafe) private var work: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-command-\(UUID().uuidString)", isDirectory: true)
        userMods = root.appendingPathComponent("mods", isDirectory: true)
        work = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    private func usageError(_ arguments: [String]) -> String? {
        do {
            _ = try ModCommand.parse(arguments)
            return nil
        } catch let error as ModCommand.UsageError {
            return error.description
        } catch {
            return "unexpected \(error)"
        }
    }

    private func run(_ arguments: [String], in directory: URL? = nil) async throws -> ModCommand.Outcome {
        await ModCommand.run(try ModCommand.parse(arguments), currentDirectory: (directory ?? work).path, userMods: userMods)
    }

    // MARK: - Arguments

    func testNewTakesANameAndAFlag() throws {
        XCTAssertEqual(try ModCommand.parse(["new", "hello"]), .new(name: "hello", repo: false))
        XCTAssertEqual(try ModCommand.parse(["new", "hello", "--repo"]), .new(name: "hello", repo: true))
        XCTAssertEqual(try ModCommand.parse(["new", "--repo", "hello"]), .new(name: "hello", repo: true))
    }

    func testCheckTakesAPathOrNone() throws {
        XCTAssertEqual(try ModCommand.parse(["check"]), .check(path: nil))
        XCTAssertEqual(try ModCommand.parse(["check", "some/mod"]), .check(path: "some/mod"))
    }

    func testHelpIsAskedForInEveryPlace() throws {
        for arguments in [["--help"], ["-h"], ["help"], ["new", "--help"], ["check", "-h"]] {
            XCTAssertEqual(try ModCommand.parse(arguments), .help, "\(arguments)")
        }
    }

    func testMistakesAreUsageErrors() {
        XCTAssertEqual(usageError([]), "needs a command: new or check")
        XCTAssertEqual(usageError(["build"]), #"unknown command "build": use new or check"#)
        XCTAssertEqual(usageError(["new"]), "new needs a name")
        XCTAssertEqual(usageError(["new", "a", "b"]), #"unexpected argument "b""#)
        XCTAssertEqual(usageError(["new", "a", "--user"]), "unknown option --user")
        XCTAssertEqual(usageError(["check", "a", "b"]), #"unexpected argument "b""#)
        XCTAssertEqual(usageError(["check", "--repo"]), "unknown option --repo")
    }

    func testTheUsageNamesBothCommands() {
        XCTAssertTrue(ModCommand.usage.contains("linkc mod new <name> [--repo]"), ModCommand.usage)
        XCTAssertTrue(ModCommand.usage.contains("linkc mod check [path]"), ModCommand.usage)
    }

    // MARK: - new

    func testNewPrintsTheFolderAndWhatToDoNextAndExitsZero() async throws {
        let outcome = try await run(["new", "hello"])
        XCTAssertEqual(outcome.status, 0)
        let lines = outcome.output.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, outcome.output)
        XCTAssertEqual(lines[0], userMods.appendingPathComponent("hello").path)
        XCTAssertTrue(lines[1].contains("linkc mod check"), lines[1])
        XCTAssertTrue(FileManager.default.fileExists(atPath: userMods.appendingPathComponent("hello/index.ts").path))
    }

    func testNewRepoSaysWhyItAsksYouToTrustIt() async throws {
        let outcome = try await run(["new", "hello", "--repo"])
        XCTAssertEqual(outcome.status, 0)
        XCTAssertEqual(outcome.output.components(separatedBy: "\n")[0], work.appendingPathComponent(".linkc/mods/hello").path)
        XCTAssertTrue(outcome.output.contains("trust"), outcome.output)
    }

    func testNewRefusesWithExitOneAndSaysWhy() async throws {
        let bad = try await run(["new", "Hello"])
        XCTAssertEqual(bad.status, 1)
        XCTAssertEqual(bad.output, "linkc mod new: " + ModManifest.invalidNameMessage("Hello"))

        _ = try await run(["new", "hello"])
        let again = try await run(["new", "hello"])
        XCTAssertEqual(again.status, 1)
        XCTAssertEqual(again.output, "linkc mod new: \(userMods.appendingPathComponent("hello").path) already exists")
    }

    // MARK: - check

    func testCheckOfAGoodModPrintsTheSummaryAndExitsZero() async throws {
        _ = try await run(["new", "hello"])
        let outcome = try await run(["check", userMods.appendingPathComponent("hello").path])
        XCTAssertEqual(outcome, ModCommand.Outcome(status: 0, output: "ok hello 0.1.0: 1 surface(s), 0 command(s)"))
    }

    func testCheckWithNoPathChecksTheCurrentFolder() async throws {
        _ = try await run(["new", "hello"])
        let outcome = try await run(["check"], in: userMods.appendingPathComponent("hello"))
        XCTAssertEqual(outcome.output, "ok hello 0.1.0: 1 surface(s), 0 command(s)")
    }

    func testCheckTakesAPathRelativeToTheCurrentFolder() async throws {
        _ = try await run(["new", "hello"])
        let outcome = try await run(["check", "hello"], in: userMods)
        XCTAssertEqual(outcome.output, "ok hello 0.1.0: 1 surface(s), 0 command(s)")
        let up = try await run(["check", "../mods/hello/"], in: work)
        XCTAssertEqual(up.output, "ok hello 0.1.0: 1 surface(s), 0 command(s)")
    }

    func testCheckOfABrokenModListsEachErrorAndExitsOne() async throws {
        _ = try await run(["new", "hello"])
        let index = userMods.appendingPathComponent("hello/index.ts")
        try Data("export function register($: LinkC): void {\n  throw new Error(\"nope\")\n}\n".utf8).write(to: index)
        let outcome = try await run(["check", userMods.appendingPathComponent("hello").path])
        XCTAssertEqual(outcome, ModCommand.Outcome(status: 1, output: "mod hello: nope (index.ts:2)"))
    }

    func testCheckOfAFolderWithNoModExitsOne() async throws {
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let outcome = try await run(["check", empty.path])
        XCTAssertEqual(outcome, ModCommand.Outcome(status: 1, output: "mod empty: mod.json not found (mod.json)"))

        let missing = try await run(["check", root.appendingPathComponent("nowhere").path])
        XCTAssertEqual(missing.status, 1)
        XCTAssertEqual(missing.output, "no folder at \(root.appendingPathComponent("nowhere").path)")
    }
}
