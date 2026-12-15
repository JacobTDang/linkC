import XCTest
@testable import LinkCKit

/// Finding mod folders on disk, and noticing when one changed.
final class ModLoaderTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-loader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func mod(_ name: String, files: [String: String] = ["mod.json": #"{ "name": "NAME", "version": "1" }"#, "index.ts": "export function register($) {}"]) throws -> URL {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.replacingOccurrences(of: "NAME", with: name).utf8).write(to: file)
        }
        return folder
    }

    func testEachFolderIsACandidateWithItsManifest() throws {
        _ = try mod("alpha")
        _ = try mod("beta")
        let found = ModLoader.scan(root, scope: .user)
        XCTAssertEqual(found.map(\.id.name), ["alpha", "beta"])
        XCTAssertEqual(try found.first?.manifest.get().version, "1")
    }

    func testFinderHiddenModIsDiscoveredButDotFoldersAreSkipped() throws {
        var folder = try mod("alpha")
        _ = try mod(".hidden")
        var values = URLResourceValues()
        values.isHidden = true
        try folder.setResourceValues(values)
        XCTAssertEqual(ModLoader.scan(root, scope: .user).map(\.id.name), ["alpha"])
    }

    func testRepoModsLiveInTheProjectsLinkCFolder() throws {
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".linkc/mods/alpha"), withIntermediateDirectories: true)
        try Data(#"{ "name": "alpha", "version": "1" }"#.utf8).write(to: project.appendingPathComponent(".linkc/mods/alpha/mod.json"))
        let found = ModLoader.discover(userMods: root.appendingPathComponent("none"), projects: [project.path])
        XCTAssertEqual(found.map(\.id), [ModID(scope: .repo(project: project.path), name: "alpha")])
        XCTAssertEqual(ModLoader.repoModsDirectory(of: project.path), project.appendingPathComponent(".linkc/mods", isDirectory: true))
    }

    func testTheFingerprintChangesWhenAnyCodeFileDoes() throws {
        let folder = try mod("alpha", files: ["mod.json": #"{ "name": "alpha", "version": "1" }"#, "index.ts": "a", "lib/util.ts": "b"])
        let before = ModLoader.fingerprint(of: folder)
        XCTAssertEqual(ModLoader.fingerprint(of: folder), before)

        try Data("bb".utf8).write(to: folder.appendingPathComponent("lib/util.ts"))
        let edited = ModLoader.fingerprint(of: folder)
        XCTAssertNotEqual(edited, before, "a .ts file in a subfolder")

        try Data("x".utf8).write(to: folder.appendingPathComponent("lib/new.ts"))
        let added = ModLoader.fingerprint(of: folder)
        XCTAssertNotEqual(added, edited)

        try Data(#"{ "name": "alpha", "version": "2" }"#.utf8).write(to: folder.appendingPathComponent("mod.json"))
        XCTAssertNotEqual(ModLoader.fingerprint(of: folder), added, "mod.json")
    }

    func testFilesThatAreNotCodeDoNotChangeTheFingerprint() throws {
        let folder = try mod("alpha")
        let before = ModLoader.fingerprint(of: folder)
        try Data("x".utf8).write(to: folder.appendingPathComponent("README.md"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("data.json"))
        XCTAssertEqual(ModLoader.fingerprint(of: folder), before, "the same files as the code hash looks at, no more")
    }

    func testHiddenFilesAndNodeModulesDoNotChangeTheFingerprint() throws {
        let folder = try mod("alpha")
        let before = ModLoader.fingerprint(of: folder)
        try Data("x".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(".hidden.ts"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent(".hidden/inside.ts"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("node_modules/types"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("node_modules/types/index.d.ts"))
        XCTAssertEqual(ModLoader.fingerprint(of: folder), before)
    }

    func testALinkedTypeScriptFileIsPartOfTheFingerprintAndFollowsItsTarget() throws {
        let folder = try mod("alpha", files: ["mod.json": #"{ "name": "alpha", "version": "1" }"#, "index.ts": "a", "real.ts": "b"])
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("alias.ts"), withDestinationURL: folder.appendingPathComponent("real.ts"))
        let before = ModLoader.fingerprint(of: folder)
        try Data("bbbb".utf8).write(to: folder.appendingPathComponent("real.ts"))
        XCTAssertNotEqual(ModLoader.fingerprint(of: folder), before)
    }

    func testAFolderWithAnUnreadableManifestIsAFailureNotMissing() throws {
        let folder = try mod("alpha")
        let manifest = folder.appendingPathComponent("mod.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path) }
        let failure = ModLoader.scan(root, scope: .user).first?.manifest
        guard case .failure(let found)? = failure else { return XCTFail("expected a failure") }
        XCTAssertTrue(found.message.hasPrefix("mod.json is unreadable"), found.message)
    }
}
