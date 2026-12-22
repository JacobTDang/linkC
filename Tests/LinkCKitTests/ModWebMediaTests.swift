import Foundation
import XCTest
@testable import LinkCKit

final class ModWebMediaTests: XCTestCase {
    func testSizeAndChunkReadScopedFileAtOffsets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("web-media-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("draft.mp4")
        try Data("0123456789".utf8).write(to: path)
        let media = ModWebMedia(path: path.path, root: root.path, mime: "video/mp4")
        XCTAssertEqual(try media.size(), 10)
        XCTAssertEqual(try media.chunk(offset: 2, count: 4), Data("2345".utf8))
        XCTAssertEqual(try media.chunk(offset: 8, count: 8), Data("89".utf8))
        XCTAssertTrue(try media.chunk(offset: 10, count: 1).isEmpty)
        XCTAssertThrowsError(try media.chunk(offset: -1, count: 1))
        XCTAssertThrowsError(try media.chunk(offset: 0, count: 0))
        XCTAssertThrowsError(try media.chunk(offset: 0, count: 1_048_577))
    }

    func testChunkRejectsReplacedFileAfterVersionWasCaptured() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("web-media-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("draft.mp4")
        try Data("original".utf8).write(to: path)
        let media = ModWebMedia(path: path.path, root: root.path, mime: "video/mp4")
        let version = try media.version()
        XCTAssertEqual(try media.chunk(offset: 0, count: 4, expected: version), Data("orig".utf8))
        let replacement = root.appendingPathComponent("replacement.mp4")
        try Data("new file".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: replacement, to: path)
        XCTAssertThrowsError(try media.chunk(offset: 4, count: 4, expected: version))
    }

    func testReplacingRegisteredFileWithOutsideSymlinkIsRefused() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("web-media-\(UUID())")
        let root = parent.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let path = root.appendingPathComponent("draft.mp4")
        let outside = parent.appendingPathComponent("outside.mp4")
        try Data("inside".utf8).write(to: path)
        try Data("outside".utf8).write(to: outside)
        let media = ModWebMedia(path: path.path, root: root.path, mime: "video/mp4")
        XCTAssertEqual(try media.size(), 6)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
        XCTAssertThrowsError(try media.size())
        XCTAssertThrowsError(try media.chunk(offset: 0, count: 6))
    }
}
