import XCTest
@testable import LinkCKit

/// Whether a file a mod names is really inside the mod's folder: the one check imports, the entry file,
/// `mod.json`, and later `$.fs` share.
final class ModFilesTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!
    nonisolated(unsafe) private var folder: URL!
    nonisolated(unsafe) private var outside: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-files-\(UUID().uuidString)")
        folder = root.appendingPathComponent("mod")
        outside = root.appendingPathComponent("elsewhere")
        let directories: [URL] = [folder.appendingPathComponent("lib"), outside]
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: folder.appendingPathComponent("index.ts"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("lib/util.ts"))
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.ts"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAFileInsideTheFolderIsContained() {
        XCTAssertNotNil(ModFiles.contained(folder.appendingPathComponent("index.ts"), in: folder))
        XCTAssertNotNil(ModFiles.contained(folder.appendingPathComponent("lib/util.ts"), in: folder))
        XCTAssertNotNil(ModFiles.contained(folder.appendingPathComponent("lib/../index.ts"), in: folder))
    }

    func testAPathThatClimbsOutIsNot() {
        XCTAssertNil(ModFiles.contained(folder.appendingPathComponent("../elsewhere/secret.ts"), in: folder))
        XCTAssertNil(ModFiles.contained(folder, in: folder), "the folder itself is not a file in it")
        XCTAssertNil(ModFiles.contained(root.appendingPathComponent("mod-sibling/index.ts"), in: folder), "a sibling whose name starts the same")
    }

    func testASymlinkedFileOrFolderThatLeadsOutIsNot() throws {
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.ts"), withDestinationURL: outside.appendingPathComponent("secret.ts"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("dir"), withDestinationURL: outside)
        XCTAssertNil(ModFiles.contained(folder.appendingPathComponent("link.ts"), in: folder))
        XCTAssertNil(ModFiles.contained(folder.appendingPathComponent("dir/secret.ts"), in: folder))
    }

    func testASymlinkThatStaysInsideIsFine() throws {
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("again.ts"), withDestinationURL: folder.appendingPathComponent("index.ts"))
        XCTAssertNotNil(ModFiles.contained(folder.appendingPathComponent("again.ts"), in: folder))
    }

    func testAModFolderThatIsItselfALinkIsTheBase() throws {
        let link = root.appendingPathComponent("dev-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertNotNil(ModFiles.contained(link.appendingPathComponent("index.ts"), in: link))
    }
}
