import XCTest
@testable import LinkCKit

/// Where the CLI finds `sucrase.js` and `linkc.d.ts`: in the resource bundle `build-app.sh` puts in the app's
/// `Contents/Resources`, whether the CLI runs from its place in the app or through the link in
/// `~/.local/bin` that `build-app.sh` makes.
final class ModResourcesTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-resources-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func make(_ path: String, _ text: String? = nil) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text ?? "").utf8).write(to: url)
        return url
    }

    func testTheBundleInTheAppIsFoundFromTheCLIInsideIt() throws {
        let cli = try make("linkC.app/Contents/MacOS/linkc-cli")
        _ = try make("linkC.app/Contents/Resources/linkC_LinkCKit.bundle/linkc.d.ts", "from the app")
        XCTAssertEqual(try ModResources.text(of: "linkc.d.ts", executable: cli), "from the app")
    }

    func testTheBundleInTheAppIsFoundFromALinkToTheCLI() throws {
        let cli = try make("linkC.app/Contents/MacOS/linkc-cli")
        _ = try make("linkC.app/Contents/Resources/linkC_LinkCKit.bundle/sucrase.js", "from the app")
        let link = root.appendingPathComponent("home/.local/bin/linkc")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)
        XCTAssertEqual(try ModResources.text(of: "sucrase.js", executable: link), "from the app")
    }

    func testTheBundleBesideABuiltCLIIsFoundThroughALink() throws {
        let cli = try make(".build/release/linkc-cli")
        _ = try make(".build/release/linkC_LinkCKit.bundle/sucrase.js", "from the build")
        let link = root.appendingPathComponent("bin/linkc")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)
        XCTAssertEqual(try ModResources.text(of: "sucrase.js", executable: link), "from the build")
    }

    func testTheAppsBundleComesBeforeOneBesideTheLinkThatBundleMainTakesForItsOwn() throws {
        let cli = try make("linkC.app/Contents/MacOS/linkc-cli")
        _ = try make("linkC.app/Contents/Resources/linkC_LinkCKit.bundle/sucrase.js", "from the app")
        let bin = root.appendingPathComponent("home/.local/bin", isDirectory: true)
        _ = try make("home/.local/bin/linkC_LinkCKit.bundle/sucrase.js", "left beside the link")
        let link = bin.appendingPathComponent("linkc")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)
        // Through the link, `Bundle.main` is the folder of the link, for its bundle and its resources.
        XCTAssertEqual(try ModResources.text(of: "sucrase.js", executable: link, main: [bin, bin]), "from the app")
    }

    func testAMissingFileSaysEveryPlaceItLookedOnce() throws {
        let cli = try make("linkC.app/Contents/MacOS/linkc-cli")
        XCTAssertThrowsError(try ModResources.text(of: "nothing-here.js", executable: cli)) { error in
            let message = (error as? ModResources.Problem)?.message ?? "\(error)"
            XCTAssertTrue(message.hasPrefix("nothing-here.js is not in the app (looked in "), message)
            XCTAssertTrue(message.contains(root.appendingPathComponent("linkC.app/Contents/Resources").resolvingSymlinksInPath().path), message)
            let places = message.dropFirst("nothing-here.js is not in the app (looked in ".count).dropLast().components(separatedBy: ", ")
            XCTAssertEqual(places.count, Set(places).count, "a place is listed twice: \(message)")
        }
    }
}
