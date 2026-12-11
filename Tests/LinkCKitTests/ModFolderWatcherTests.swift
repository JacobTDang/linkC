import os
import XCTest
@testable import LinkCKit

/// The FSEvents watch hot reload stands on, against a real folder.
final class ModFolderWatcherTests: XCTestCase {
    nonisolated(unsafe) private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("mod"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAWriteDeepInsideTheFolderIsReported() throws {
        let heard = expectation(description: "a change was reported")
        heard.assertForOverFulfill = false
        let watcher = try FSEventsFolderWatcher(directory: folder, filter: .mods(in: folder)) { heard.fulfill() }
        defer { watcher.stop() }
        try Data("export const x = 1".utf8).write(to: folder.appendingPathComponent("mod/index.ts"))
        wait(for: [heard], timeout: 10)
    }

    func testAStoppedWatcherSaysNothingMore() throws {
        let heard = expectation(description: "no change after stop")
        heard.isInverted = true
        let watcher = try FSEventsFolderWatcher(directory: folder, filter: .mods(in: folder)) { heard.fulfill() }
        watcher.stop()
        watcher.stop()   // stopping twice is harmless
        try Data("x".utf8).write(to: folder.appendingPathComponent("mod/index.ts"))
        wait(for: [heard], timeout: 0.3)
    }

    func testAFolderThatIsNotThereStillWatchesButAFailedStreamThrows() throws {
        // FSEvents accepts a path that does not exist yet: the host only watches folders it saw, so this
        // pins that nothing throws for one that vanished between the look and the watch.
        let watcher = try FSEventsFolderWatcher(directory: folder.appendingPathComponent("not-yet"), filter: .mods(in: folder)) {}
        watcher.stop()
    }

    // MARK: - What is worth hearing about

    func testChangesInsideAClaudeCodeModAreNotHeard() throws {
        let quiet = expectation(description: "no change was reported")
        quiet.isInverted = true
        let types = folder.appendingPathComponent("claude-mod/.claude-plugin/types")
        try FileManager.default.createDirectory(at: types, withIntermediateDirectories: true)
        // FSEvents can still report the folders made a moment ago to a stream started right after.
        Thread.sleep(forTimeInterval: 0.6)
        let watcher = try FSEventsFolderWatcher(directory: folder, filter: .mods(in: folder)) { quiet.fulfill() }
        defer { watcher.stop() }
        try Data("x".utf8).write(to: types.appendingPathComponent("api.d.ts"))
        wait(for: [quiet], timeout: 0.5)
    }

    func testAProjectRootIsWatchedForItsLinkcFolderOnly() throws {
        let linkc = expectation(description: "the .linkc folder was reported")
        linkc.assertForOverFulfill = false
        let watcher = try FSEventsFolderWatcher(directory: folder, filter: .projectRoot(folder)) { linkc.fulfill() }
        defer { watcher.stop() }
        try Data("x".utf8).write(to: folder.appendingPathComponent("mod/index.ts"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".linkc/mods/new"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent(".linkc/mods/new/mod.json"))
        wait(for: [linkc], timeout: 10)
    }

    func testNothingIsReportedOnceStopHasReturned() throws {
        let modFolder = folder.appendingPathComponent("mod")
        for round in 0..<4 {
            let count = OSAllocatedUnfairLock(initialState: 0)
            let watcher = try FSEventsFolderWatcher(directory: folder, filter: .mods(in: folder)) { count.withLock { $0 += 1 } }
            let writing = DispatchQueue(label: "linkC.test-writer")
            writing.async {
                for index in 0..<40 { try? Data("\(round)".utf8).write(to: modFolder.appendingPathComponent("f\(index).ts")) }
            }
            Thread.sleep(forTimeInterval: 0.05)
            watcher.stop()
            let atStop = count.withLock { $0 }
            Thread.sleep(forTimeInterval: 0.08)
            XCTAssertEqual(count.withLock { $0 }, atStop, "a callback ran after stop returned")
            writing.sync {}
        }
    }
}

/// Which changed paths the host should look at: the rule the watcher and the host's fake share.
final class ModWatchFilterTests: XCTestCase {
    private let mods = ModWatchFilter.mods(in: URL(fileURLWithPath: "/work/repo/.linkc/mods"))
    private let project = ModWatchFilter.projectRoot(URL(fileURLWithPath: "/work/repo"))

    func testAModsFolderCaresAboutFilesInsideItsMods() {
        XCTAssertTrue(mods.isRelevant("/work/repo/.linkc/mods/progress/index.ts"))
        XCTAssertTrue(mods.isRelevant("/work/repo/.linkc/mods/progress/lib/util.ts"))
        XCTAssertTrue(mods.isRelevant("/work/repo/.linkc/mods/progress"), "a mod folder made or removed")
        XCTAssertTrue(mods.isRelevant("/work/repo/.linkc/mods"), "the folder itself")
    }

    func testAModsFolderIgnoresClaudeCodeModsHiddenFilesAndDependencies() {
        XCTAssertFalse(mods.isRelevant("/work/repo/.linkc/mods/inline-images/.claude-plugin/types/api.d.ts"))
        XCTAssertFalse(mods.isRelevant("/work/repo/.linkc/mods/progress/.DS_Store"))
        XCTAssertFalse(mods.isRelevant("/work/repo/.linkc/mods/progress/node_modules/x/index.js"))
        XCTAssertFalse(mods.isRelevant("/elsewhere/index.ts"))
    }

    func testAModsFolderIgnoresExactlyWhatIsNotACodePath() {
        let base = "/work/repo/.linkc/mods/progress/"
        for relative in [".hidden/x.ts", "lib/.x.ts", ".x.ts", "node_modules/x.ts", "lib/node_modules/x/y.ts", "a/.b/c/d.ts"] {
            XCTAssertTrue(ModCode.isExcluded(path: relative), relative)
            XCTAssertFalse(mods.isRelevant(base + relative), relative)
        }
        for relative in ["index.ts", "mod.json", "lib/x.ts", "hidden/x.ts", "lib/node_modules_not/x.ts", "lib"] {
            XCTAssertFalse(ModCode.isExcluded(path: relative), relative)
            XCTAssertTrue(mods.isRelevant(base + relative), relative)
        }
    }

    func testAProjectRootCaresOnlyAboutItsLinkcFolder() {
        XCTAssertTrue(project.isRelevant("/work/repo/.linkc"))
        XCTAssertTrue(project.isRelevant("/work/repo/.linkc/mods"))
        XCTAssertTrue(project.isRelevant("/work/repo/.linkc/mods/new/mod.json"))
        XCTAssertFalse(project.isRelevant("/work/repo/.linkc/inbox.json"), "linkC's own files in .linkc are written all the time")
        XCTAssertFalse(project.isRelevant("/work/repo/.linkc/board/map.json"))
        XCTAssertFalse(project.isRelevant("/work/repo/.linkc/modsy/x"))
        XCTAssertFalse(project.isRelevant("/work/repo/Sources/main.swift"))
        XCTAssertFalse(project.isRelevant("/work/repo/.linkcache/x"))
        XCTAssertFalse(project.isRelevant("/work/repo/.git/index"))
        XCTAssertFalse(project.isRelevant("/work/repo"), "the root folder itself changing")
    }
}
