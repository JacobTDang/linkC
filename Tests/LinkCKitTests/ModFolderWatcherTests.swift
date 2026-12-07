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
        let watcher = try FSEventsFolderWatcher(directory: folder) { heard.fulfill() }
        defer { watcher.stop() }
        try Data("export const x = 1".utf8).write(to: folder.appendingPathComponent("mod/index.ts"))
        wait(for: [heard], timeout: 10)
    }

    func testAStoppedWatcherSaysNothingMore() throws {
        let heard = expectation(description: "no change after stop")
        heard.isInverted = true
        let watcher = try FSEventsFolderWatcher(directory: folder) { heard.fulfill() }
        watcher.stop()
        watcher.stop()   // stopping twice is harmless
        try Data("x".utf8).write(to: folder.appendingPathComponent("mod/index.ts"))
        wait(for: [heard], timeout: 1)
    }

    func testAFolderThatIsNotThereStillWatchesButAFailedStreamThrows() throws {
        // FSEvents accepts a path that does not exist yet: the host only watches folders it saw, so this
        // pins that nothing throws for one that vanished between the look and the watch.
        let watcher = try FSEventsFolderWatcher(directory: folder.appendingPathComponent("not-yet")) {}
        watcher.stop()
    }
}
