import XCTest
@testable import LinkCKit

@MainActor
final class WebMediaPostTests: XCTestCase {
    func testAgentAttachmentsAreScopedToTheirOwnMod() async throws {
        let harness = try ModHostHarness()
        defer { harness.cleanUp() }
        let scope = ModScope.repo(project: harness.projectA)
        let own = harness.posts.folder(for: ModID(scope: scope, name: "own"))
        let other = harness.posts.folder(for: ModID(scope: scope, name: "other"))
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let image = own.appendingPathComponent("posted.png")
        let audio = own.appendingPathComponent("posted.mp3")
        let video = own.appendingPathComponent("posted.mp4")
        let foreign = other.appendingPathComponent("private.mp3")
        try Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).write(to: image)
        try Data("ID3audio".utf8).write(to: audio)
        try Data([0, 0, 0, 16] + Array("ftypisom".utf8) + [0, 0, 0, 0]).write(to: video)
        try Data("ID3private".utf8).write(to: foreign)
        func js(_ path: URL) throws -> String { String(decoding: try JSONEncoder().encode(path.path), as: UTF8.self) }
        let source = """
        export function register($) {
          const image = $.web.media(\(try js(image)))
          const audio = $.web.media(\(try js(audio)))
          const video = $.web.media(\(try js(video)))
          let foreignAllowed = true
          try { $.web.media(\(try js(foreign))) } catch (_) { foreignAllowed = false }
          $.web.publish({ image, audio, video, foreignAllowed })
        }
        """
        try harness.writeMod("own", in: harness.repoMods(harness.projectA), permissions: ["web", "fs:read", "data"], index: source, files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let web = try XCTUnwrap(host.surfaces(.tab, project: harness.projectA).first?.web)
        XCTAssertEqual(Set(web.page.media.values.map(\.mime)), Set(["image/png", "audio/mpeg", "video/mp4"]))
        guard case let .object(data) = web.published else { return XCTFail("missing published attachment URLs") }
        XCTAssertEqual(data["foreignAllowed"], .bool(false))
        for key in ["image", "audio", "video"] {
            guard case let .string(url) = data[key] else { return XCTFail("missing \(key) URL") }
            XCTAssertTrue(url.hasPrefix("media/"))
            XCTAssertFalse(url.contains(harness.root.path))
        }
    }

    func testAbsolutePostPathsRequireDataPermission() async throws {
        let harness = try ModHostHarness()
        defer { harness.cleanUp() }
        let scope = ModScope.repo(project: harness.projectA)
        let folder = harness.posts.folder(for: ModID(scope: scope, name: "nodata"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("post.mp3")
        try Data("ID3audio".utf8).write(to: audio)
        let argument = String(decoding: try JSONEncoder().encode(audio.path), as: UTF8.self)
        try harness.writeMod("nodata", in: harness.repoMods(harness.projectA), permissions: ["web", "fs:read"], index: "export function register($) { $.web.media(\(argument)) }", files: ["web/index.html": "<html></html>"])
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let mod = try XCTUnwrap(host.mods.first { $0.id == ModID(scope: scope, name: "nodata") })
        XCTAssertEqual(mod.state, .error)
        XCTAssertTrue(mod.lastError?.contains("outside") == true)
    }
}
