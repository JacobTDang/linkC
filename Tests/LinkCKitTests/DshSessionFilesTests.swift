import XCTest
@testable import LinkCKit

/// The files a dsh chat writes its session's id to, for linkC to read (Continue, restore).
final class DshSessionFilesTests: XCTestCase {
    private var root: URL!
    private var files: DshSessionFiles!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dsh-session-files-\(UUID().uuidString)/dsh-sessions")
        files = DshSessionFiles(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testPrepareMakesAPrivateFolderAndNamesTheSessionsFile() throws {
        let file = try files.prepare(sessionId: "S-1")
        XCTAssertEqual(file, root.appendingPathComponent("S-1.id"))
        let permissions = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the chat creates it")
    }

    func testPrepareRemovesAFileLeftByAnEarlierRun() throws {
        let file = try files.prepare(sessionId: "S-1")
        try "session-old".write(to: file, atomically: true, encoding: .utf8)
        _ = try files.prepare(sessionId: "S-1")
        XCTAssertNil(try files.id(for: "S-1"), "an id from before is not this run's")
    }

    func testTheIdIsWhatTheChatWroteWithoutSurroundingWhitespace() throws {
        let file = try files.prepare(sessionId: "S-1")
        try " session-abc\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try files.id(for: "S-1"), "session-abc")
    }

    func testNoFileOrAnEmptyOneIsNoId() throws {
        XCTAssertNil(try files.id(for: "S-1"), "no folder yet")
        let file = try files.prepare(sessionId: "S-1")
        XCTAssertNil(try files.id(for: "S-1"))
        try "  \n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(try files.id(for: "S-1"))
    }

    func testAFileThatCannotBeReadIsAnError() throws {
        let file = try files.prepare(sessionId: "S-1")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try files.id(for: "S-1"))
    }

    func testRemoveDeletesTheFileAndToleratesNone() throws {
        let file = try files.prepare(sessionId: "S-1")
        try "session-abc".write(to: file, atomically: true, encoding: .utf8)
        try files.remove(sessionId: "S-1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try files.remove(sessionId: "S-1")
        try files.remove(sessionId: "never-prepared")
    }

    func testSweepRemovesEveryFileAndToleratesNoFolder() throws {
        try files.sweep()
        for id in ["A", "B"] {
            try "session-\(id)".write(to: try files.prepare(sessionId: id), atomically: true, encoding: .utf8)
        }
        try files.sweep()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}
