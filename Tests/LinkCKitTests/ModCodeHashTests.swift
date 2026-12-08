import CryptoKit
import XCTest
@testable import LinkCKit

/// The code hash a repo mod's trust is kept against: `mod.json` and every `.ts` file, by path, in order.
final class ModCodeHashTests: XCTestCase {
    private var root: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-code-hash-\(UUID().uuidString)")
        folder = root.appendingPathComponent("progress")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("mod.json", #"{ "name": "progress", "version": "1.0.0" }"#)
        try write("index.ts", "export function register($) {}")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func hash() throws -> String { try ModCodeHash.compute(of: folder) }

    func testTheHashIsTheSha256OfEachPathAndItsBytesInSortedOrder() throws {
        try write("lib/util.ts", "export const x = 1")
        var material = Data()
        for (path, text) in [
            ("index.ts", "export function register($) {}"), ("lib/util.ts", "export const x = 1"),
            ("mod.json", #"{ "name": "progress", "version": "1.0.0" }"#),
        ] {
            material += Data(path.utf8) + Data([0]) + Data(text.utf8) + Data([0])
        }
        let expected = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try hash(), expected)
    }

    func testTheSameFilesGiveTheSameHash() throws {
        XCTAssertEqual(try hash(), try hash())
    }

    func testAChangeToAnyTypeScriptFileOrTheManifestChangesIt() throws {
        try write("lib/util.ts", "export const x = 1")
        let before = try hash()
        try write("lib/util.ts", "export const x = 2")
        let afterHelper = try hash()
        XCTAssertNotEqual(before, afterHelper)
        try write("index.ts", "export function register($) { $.toast('hi') }")
        let afterIndex = try hash()
        XCTAssertNotEqual(afterHelper, afterIndex)
        try write("mod.json", #"{ "name": "progress", "version": "1.0.0", "description": "now with words" }"#)
        XCTAssertNotEqual(afterIndex, try hash())
    }

    func testANewTypeScriptFileOrANewPathChangesIt() throws {
        let before = try hash()
        try write("extra.ts", "export {}")
        let added = try hash()
        XCTAssertNotEqual(before, added)
        try FileManager.default.moveItem(at: folder.appendingPathComponent("extra.ts"), to: folder.appendingPathComponent("other.ts"))
        XCTAssertNotEqual(added, try hash(), "the path is part of what is hashed")
    }

    func testFilesThatAreNotCodeDoNotChangeIt() throws {
        let before = try hash()
        try write("README.md", "words")
        try write("data.json", "{}")
        try write("images/shot.png", "not really")
        XCTAssertEqual(try hash(), before)
    }

    func testAHiddenTypeScriptFileCounts() throws {
        let before = try hash()
        try write(".hidden/secret.ts", "export {}")
        XCTAssertNotEqual(try hash(), before, "a mod may import it, so it is code")
    }

    func testALinkToAFileInsideTheFolderIsRead() throws {
        try write("real.ts", "export const a = 1")
        let before = try hash()
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("alias.ts"), withDestinationURL: folder.appendingPathComponent("real.ts"))
        XCTAssertNotEqual(try hash(), before, "the alias is a path of its own")
    }

    func testALinkOutOfTheFolderFailsLoudly() throws {
        let outside = root.appendingPathComponent("elsewhere.ts")
        try Data("export const x = 1".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("sneaky.ts"), withDestinationURL: outside)
        XCTAssertThrowsError(try hash()) { error in
            let failure = error as? ModFailure
            XCTAssertEqual(failure?.file, "sneaky.ts")
            XCTAssertTrue(failure?.message.contains("outside the mod folder") == true, "\(error)")
        }
    }

    func testADanglingLinkFailsLoudly() throws {
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("gone.ts"), withDestinationURL: folder.appendingPathComponent("nowhere.ts"))
        XCTAssertThrowsError(try hash()) { XCTAssertEqual(($0 as? ModFailure)?.file, "gone.ts") }
    }

    func testAFileThatCannotBeReadFailsLoudly() throws {
        try write("locked.ts", "export {}")
        let locked = folder.appendingPathComponent("locked.ts")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try hash()) { error in
            XCTAssertEqual((error as? ModFailure)?.file, "locked.ts")
            XCTAssertTrue((error as? ModFailure)?.message.contains("could not be read") == true, "\(error)")
        }
    }

    func testAFolderNamedLikeCodeIsNotRead() throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("odd.ts"), withIntermediateDirectories: true)
        XCTAssertNoThrow(try hash())
    }

    func testAMissingManifestFailsLoudly() throws {
        try FileManager.default.removeItem(at: folder.appendingPathComponent("mod.json"))
        XCTAssertThrowsError(try hash()) { XCTAssertEqual(($0 as? ModFailure)?.file, "mod.json") }
    }
}
