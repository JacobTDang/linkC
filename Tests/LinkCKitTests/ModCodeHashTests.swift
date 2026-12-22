import CryptoKit
import XCTest
@testable import LinkCKit

/// The code of a mod, read once, and the hash a repo mod's trust is kept against: `mod.json` and every `.ts`
/// file that is not hidden or in `node_modules`, by path, in order.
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

    private func snapshot() throws -> ModCodeSnapshot { try ModCodeSnapshot.take(of: folder) }

    private func hash() throws -> String { try snapshot().hash }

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

    func testHiddenAndDependencyFilesAreNotCode() throws {
        let before = try hash()
        for path in [".hidden/secret.ts", "lib/.private.ts", ".root.ts", "node_modules/pkg/index.ts", "lib/node_modules/x.ts", "lib/.cache/deep/y.ts"] {
            try write(path, "export const x = 1")
        }
        XCTAssertEqual(try hash(), before, "a hidden file or one in node_modules is not code, so it is not hashed")
        XCTAssertEqual(Set(try snapshot().files.keys), ["mod.json", "index.ts"], "nor is it in the snapshot, so it cannot run")
    }

    func testAFolderThatOnlyLooksLikeAHiddenOneOrNodeModulesIsCode() throws {
        for path in ["hidden/a.ts", "lib/node_modules_but_not/b.ts", "lib/my.node_modules/c.ts", "lib/a.b.ts"] { try write(path, "export {}") }
        XCTAssertEqual(
            Set(try snapshot().files.keys),
            ["mod.json", "index.ts", "hidden/a.ts", "lib/node_modules_but_not/b.ts", "lib/my.node_modules/c.ts", "lib/a.b.ts"])
    }

    func testTypeScriptFilesAreRecognisedWhateverTheirCase() throws {
        try write("lib/Upper.TS", "export {}")
        XCTAssertTrue(try snapshot().files.keys.contains("lib/Upper.TS"))
    }

    func testWebBundleIsSnapshottedAndChangesHashAndFingerprint() throws {
        try write("mod.json", #"{ "name": "progress", "version": "1.0.0", "permissions": ["web"] }"#)
        try write("web/index.html", "<script src=app.js></script>")
        try write("web/app.js", "first")
        try write("web/style.css", "body {}")
        let taken = try snapshot()
        let fingerprint = ModLoader.fingerprint(of: folder)
        try write("web/app.js", "changed bytes")
        XCTAssertEqual(taken.files["web/app.js"], Data("first".utf8))
        XCTAssertNotEqual(taken.hash, try hash())
        XCTAssertNotEqual(fingerprint, ModLoader.fingerprint(of: folder))
        XCTAssertNotNil(taken.files["web/index.html"])
        XCTAssertNotNil(taken.files["web/style.css"])
    }

    func testEnumerationUsesCapturedManifest() throws {
        let captured = Data(#"{ "name": "progress", "version": "1.0.0", "permissions": ["web"] }"#.utf8)
        try write("web/index.html", "captured")
        // The manifest on disk differs from the one already captured by the snapshot.
        XCTAssertTrue(try ModCode.paths(in: folder, manifest: captured).contains("web/index.html"))
    }

    func testWebAssetsRespectLimitsAndRejectSymlinks() throws {
        try write("mod.json", #"{ "name": "progress", "version": "1.0.0", "permissions": ["web"] }"#)
        try write("web/index.html", String(repeating: "x", count: 600))
        XCTAssertThrowsError(try ModCodeSnapshot.take(of: folder, fileLimit: 500))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("web/alias"), withDestinationURL: folder.appendingPathComponent("web/index.html"))
        XCTAssertThrowsError(try snapshot()) { XCTAssertEqual(($0 as? ModFailure)?.file, "web/alias") }
    }

    func testWebFilesOfNativeModDoNotChangeCodeHash() throws {
        let before = try hash()
        try write("web/index.html", "not enabled")
        XCTAssertEqual(before, try hash())
    }

    // MARK: - The snapshot

    func testTheSnapshotHoldsTheBytesOfEveryCodeFileAndNothingElse() throws {
        try write("lib/util.ts", "export const x = 1")
        try write("README.md", "words")
        try write("data.json", "{}")
        try write(".hidden/secret.ts", "export {}")
        let snapshot = try snapshot()
        XCTAssertEqual(snapshot.files, [
            "mod.json": Data(#"{ "name": "progress", "version": "1.0.0" }"#.utf8),
            "index.ts": Data("export function register($) {}".utf8),
            "lib/util.ts": Data("export const x = 1".utf8),
        ])
    }

    func testTheHashIsOfTheBytesInTheSnapshotNotOfTheFolderAfterwards() throws {
        let taken = try snapshot()
        let before = taken.hash
        try write("index.ts", "export function register($) { $.toast('changed after the snapshot') }")
        try write("late.ts", "export {}")
        XCTAssertEqual(taken.hash, before)
        XCTAssertEqual(taken.files["index.ts"], Data("export function register($) {}".utf8), "the snapshot keeps what was read")
        XCTAssertNil(taken.files["late.ts"])
        XCTAssertNotEqual(try hash(), before, "a snapshot taken now has other bytes")
    }

    func testASnapshotMadeOfTheSameFilesHasTheSameHashWhereverTheyCameFrom() throws {
        let direct = ModCodeSnapshot(files: try snapshot().files)
        XCTAssertEqual(direct.hash, try hash())
        XCTAssertNotEqual(ModCodeSnapshot(files: ["index.ts": Data("a".utf8)]).hash, ModCodeSnapshot(files: ["index.ts": Data("b".utf8)]).hash)
        XCTAssertNotEqual(ModCodeSnapshot(files: ["a.ts": Data("x".utf8)]).hash, ModCodeSnapshot(files: ["b.ts": Data("x".utf8)]).hash, "the path counts")
    }

    func testMoreCodeThanTheTotalLimitFailsLoudly() throws {
        try write("lib/a.ts", String(repeating: "/", count: 600))
        try write("lib/b.ts", String(repeating: "/", count: 600))
        XCTAssertNoThrow(try ModCodeSnapshot.take(of: folder, totalLimit: 2_000))
        XCTAssertThrowsError(try ModCodeSnapshot.take(of: folder, totalLimit: 1_200)) { error in
            XCTAssertTrue((error as? ModFailure)?.message.contains("in all") == true, "\(error)")
        }
    }

    func testAFileOverTheFileLimitFailsLoudlyNamingIt() throws {
        try write("lib/big.ts", String(repeating: "/", count: 600))
        XCTAssertThrowsError(try ModCodeSnapshot.take(of: folder, fileLimit: 500)) { error in
            XCTAssertEqual((error as? ModFailure)?.file, "lib/big.ts")
            XCTAssertTrue((error as? ModFailure)?.message.contains("limit") == true, "\(error)")
        }
    }

    func testAFolderThatCannotBeListedFailsLoudly() throws {
        try write("lib/a.ts", "export {}")
        let lib = folder.appendingPathComponent("lib")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lib.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lib.path) }
        XCTAssertThrowsError(try snapshot()) { error in
            XCTAssertEqual((error as? ModFailure)?.file, "lib")
            XCTAssertTrue((error as? ModFailure)?.message.contains("could not be listed") == true, "\(error)")
        }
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
