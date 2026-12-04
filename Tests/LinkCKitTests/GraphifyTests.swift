import XCTest
@testable import LinkCKit

final class GraphifyTests: XCTestCase {
    func testTheSearchIsPathFirstThenTheUserBinDirectories() {
        XCTAssertEqual(
            Graphify.searchDirectories(path: "/usr/bin:/opt/homebrew/bin", home: "/Users/me"),
            ["/usr/bin", "/opt/homebrew/bin", "/Users/me/.local/bin", "/usr/local/bin"])
    }

    func testWithNoPathTheSearchIsTheUserBinDirectories() {
        XCTAssertEqual(
            Graphify.searchDirectories(path: nil, home: "/Users/me"),
            ["/Users/me/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
    }

    /// A relative PATH entry names a folder of whatever directory linkc-mcp runs in: a repo could plant a `graphify` there.
    func testEmptyAndRelativePathEntriesAreNotSearched() {
        XCTAssertEqual(
            Graphify.searchDirectories(path: ":.:bin:/usr/bin:", home: "/Users/me"),
            ["/usr/bin", "/Users/me/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
    }

    func testADirectoryOnPathAndInTheUserBinDirectoriesIsSearchedOnce() {
        XCTAssertEqual(
            Graphify.searchDirectories(path: "/Users/me/.local/bin:/usr/bin", home: "/Users/me"),
            ["/Users/me/.local/bin", "/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"])
    }

    func testTheFirstDirectoryWithAnExecutableWins() {
        var asked: [String] = []
        let found = Graphify.resolve(in: ["/a", "/b", "/c"]) { path in
            asked.append(path)
            return path == "/b/graphify" || path == "/c/graphify"
        }
        XCTAssertEqual(found, "/b/graphify")
        XCTAssertEqual(asked, ["/a/graphify", "/b/graphify"])
    }

    func testNothingFoundIsNil() {
        XCTAssertNil(Graphify.resolve(in: ["/a", "/b"]) { _ in false })
    }

    func testTheLiveResolveLooksInPathAndTheUserBinDirectories() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-graphify-\(UUID().uuidString)")
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertNil(Graphify.resolve(environment: ["PATH": "/nonexistent"], home: home.path))

        let tool = bin.appendingPathComponent("graphify")
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        XCTAssertNil(Graphify.resolve(environment: ["PATH": "/nonexistent"], home: home.path), "a file that is not executable")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        XCTAssertEqual(Graphify.resolve(environment: ["PATH": "/nonexistent"], home: home.path), tool.path)
    }

    func testTheInstallCommandIsTheOneThatPutsGraphifyInTheUserBinDirectory() {
        XCTAssertEqual(Graphify.installCommand, #"uv tool install "graphifyy[mcp]""#)
    }

    func testSettingsSaysWhereGraphifyWasFound() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(
            Graphify.settingsDetail(foundAt: "\(home)/.local/bin/graphify"),
            "Agents ask a local graph of the code where things are and what calls them, instead of reading files. Graphify is at ~/.local/bin/graphify.")
    }

    func testSettingsSaysGraphifyIsMissingAndHowToInstallIt() {
        XCTAssertEqual(
            Graphify.settingsDetail(foundAt: nil),
            #"Graphify was not found, so agents are not offered the tool. Install it with: uv tool install "graphifyy[mcp]""#)
    }
}
