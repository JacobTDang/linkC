import XCTest
@testable import LinkCKit

/// `$.fs`: reads inside the project for a repo mod, inside the mod folder for a user mod, and loud errors
/// for everything else.
@MainActor
final class ModFsTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func write(_ text: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// Loads a repo mod in project A whose `register` runs `body`, and returns what it said and its error.
    private func runRepoMod(_ body: String, permissions: [String] = ["fs:read"]) async throws -> (said: [String], error: String?) {
        try harness.writeMod("reader", in: harness.repoMods(harness.projectA), permissions: permissions, index: """
        export function register($: LinkC): void {
        \(body)
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        return (harness.said, host.mods.first?.lastError)
    }

    func testEveryCallNeedsTheFsReadPermission() async throws {
        let calls = [#"$.fs.read("a")"#, #"$.fs.list(".")"#, #"$.fs.watch(".", () => {})"#]
        for (index, call) in calls.enumerated() { try harness.writeMod("none-\(index)", index: "export function register($: LinkC): void {\n  \(call)\n}") }
        let host = try harness.makeHost()
        await host.start(projects: [])
        for index in calls.indices {
            XCTAssertEqual(host.mods.first { $0.name == "none-\(index)" }?.lastError,
                           #"mod none-\#(index): permission "fs:read" not declared in mod.json (index.ts:2)"#)
        }
    }

    func testARepoModReadsAndListsItsOwnProject() async throws {
        try write("step 3", to: harness.projectA + "/progress/status.txt")
        try write("x", to: harness.projectA + "/progress/sheet.png")
        let result = try await runRepoMod("""
          $.toast([
            $.fs.read("progress/status.txt"),
            $.fs.read("\(harness.projectA)/progress/status.txt"),
            $.fs.read("./progress/../progress/status.txt"),
            JSON.stringify($.fs.list("progress")),
          ].join("|"))
        """)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.said, [
            "step 3|step 3|step 3|"
                + #"[{"name":"sheet.png","isDirectory":false,"size":1},{"name":"status.txt","isDirectory":false,"size":6}]"#,
        ])
    }

    func testListingTheProjectItselfWorksAndFoldersAreMarked() async throws {
        try write("x", to: harness.projectA + "/docs/a.md")
        let result = try await runRepoMod(#"$.toast($.fs.list(".").filter((e: any) => e.name === "docs").map((e: any) => e.isDirectory).join())"#)
        XCTAssertEqual(result.said, ["true"])
    }

    func testARepoModCannotReachOutsideItsProject() async throws {
        try write("secret", to: harness.projectB + "/secret.txt")
        try write("elsewhere", to: harness.root.path + "/elsewhere.txt")
        let outside = harness.root.appendingPathComponent("target").path
        try write("linked", to: outside + "/data.txt")
        try FileManager.default.createSymbolicLink(atPath: harness.projectA + "/link", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: harness.projectA + "/file-link", withDestinationPath: harness.projectB + "/secret.txt")
        let paths = ["../other-repo/secret.txt", "/etc/hosts", harness.projectB + "/secret.txt", "link/data.txt", "file-link", "a/../../elsewhere.txt", ".."]
        for path in paths {
            let result = try await runRepoMod(#"$.fs.read("\#(path)")"#)
            XCTAssertEqual(result.error, #"mod reader: $.fs.read: "\#(path)" is outside this repo: a repo mod sees only its own project (index.ts:2)"#, path)
            XCTAssertEqual(result.said, [], path)
            harness.cleanSurfaces()
        }
    }

    func testListAndWatchAreScopedToo() async throws {
        let list = try await runRepoMod(#"$.fs.list("../other-repo")"#)
        XCTAssertEqual(list.error, #"mod reader: $.fs.list: "../other-repo" is outside this repo: a repo mod sees only its own project (index.ts:2)"#)
        let watch = try await runRepoMod(#"$.fs.watch("/", () => {})"#)
        XCTAssertEqual(watch.error, #"mod reader: $.fs.watch: "/" is outside this repo: a repo mod sees only its own project (index.ts:2)"#)
    }

    func testAUserModSeesOnlyItsOwnFolder() async throws {
        let folder = try harness.writeMod("mine", permissions: ["fs:read"], index: """
        export function register($: LinkC): void {
          $.toast($.fs.read("notes.txt"))
          $.fs.read("../other.txt")
        }
        """)
        try write("my notes", to: folder.path + "/notes.txt")
        try write("not yours", to: harness.userMods.path + "/other.txt")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(harness.said, ["my notes"])
        XCTAssertEqual(host.mods.first { $0.name == "mine" }?.lastError,
                       #"mod mine: $.fs.read: "../other.txt" is outside the mod folder: a user mod sees only its own folder (index.ts:3)"#)
    }

    func testFilesAndFoldersAreNotMixedUp() async throws {
        try write("x", to: harness.projectA + "/f.txt")
        try FileManager.default.createDirectory(atPath: harness.projectA + "/d", withIntermediateDirectories: true)
        let cases = [
            (#"$.fs.read("missing.txt")"#, #"$.fs.read: no such file "missing.txt""#),
            (#"$.fs.read("d")"#, #"$.fs.read: "d" is a folder, not a file"#),
            (#"$.fs.list("f.txt")"#, #"$.fs.list: "f.txt" is a file, not a folder"#),
            (#"$.fs.list("missing")"#, #"$.fs.list: no such folder "missing""#),
            (#"$.fs.watch("f.txt", () => {})"#, #"$.fs.watch: "f.txt" is a file: it watches folders"#),
            ("$.fs.read(5)", "$.fs.read needs a path"),
            (#"$.fs.watch("d", 5)"#, "$.fs.watch needs a function"),
        ]
        for (call, message) in cases {
            let result = try await runRepoMod(call)
            XCTAssertEqual(result.error, "mod reader: \(message) (index.ts:2)", call)
            harness.cleanSurfaces()
        }
    }

    func testAFileOverTwoMegabytesIsRefusedAndNonTextToo() async throws {
        let big = Data(repeating: 0x61, count: 2 * 1024 * 1024 + 1)
        try big.write(to: URL(fileURLWithPath: harness.projectA + "/big.txt"))
        try Data([0xff, 0xfe, 0x00, 0x80]).write(to: URL(fileURLWithPath: harness.projectA + "/binary.bin"))
        try Data(repeating: 0x61, count: 2 * 1024 * 1024).write(to: URL(fileURLWithPath: harness.projectA + "/exact.txt"))
        let tooBig = try await runRepoMod(#"$.fs.read("big.txt")"#)
        XCTAssertEqual(tooBig.error, #"mod reader: $.fs.read: "big.txt" is 2049 KB, over the 2048 KB limit (index.ts:2)"#)
        harness.cleanSurfaces()
        let binary = try await runRepoMod(#"$.fs.read("binary.bin")"#)
        XCTAssertEqual(binary.error, #"mod reader: $.fs.read: "binary.bin" is not UTF-8 text (index.ts:2)"#)
        harness.cleanSurfaces()
        let exact = try await runRepoMod(#"$.toast(String($.fs.read("exact.txt").length))"#)
        XCTAssertEqual(exact.said, ["2097152"])
    }

    func testWatchCallsTheHandlerWhenTheFolderChangesAndStopsOnReload() async throws {
        try write("x", to: harness.projectA + "/progress/a.txt")
        let folder = try harness.writeMod("watcher", in: harness.repoMods(harness.projectA), permissions: ["fs:read"], index: """
        export function register($: LinkC): void {
          $.fs.watch("progress", () => $.toast("changed"))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let root = try XCTUnwrap(harness.watchers.started.first { $0.root.lastPathComponent == "progress" }?.root.path)
        XCTAssertTrue(root.hasSuffix("/progress"), root)

        harness.watchers.fire(path: harness.projectA + "/progress/a.txt")
        for _ in 0..<10_000 where harness.said.isEmpty { await Task.yield() }
        XCTAssertEqual(harness.said, ["changed"])
        harness.watchers.fire(path: harness.projectA + "/elsewhere/a.txt")
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(harness.said, ["changed"], "a change elsewhere is not this watch's")

        try Data("export function register($: LinkC): void {}  ".utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertFalse(harness.watchers.active.contains(root), "the reload stopped the old watch")
    }

    func testAHandlerThatThrowsTurnsTheModOff() async throws {
        try write("x", to: harness.projectA + "/progress/a.txt")
        try harness.writeMod("bad-watch", in: harness.repoMods(harness.projectA), permissions: ["fs:read"], index: """
        export function register($: LinkC): void {
          $.fs.watch("progress", () => { throw new Error("watch broke") })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        harness.watchers.fire(path: harness.projectA + "/progress/a.txt")
        for _ in 0..<10_000 where host.mods.first?.state == .on { await Task.yield() }
        XCTAssertEqual(host.mods.first?.lastError, "mod bad-watch: watch broke (index.ts:2)")
    }
}
