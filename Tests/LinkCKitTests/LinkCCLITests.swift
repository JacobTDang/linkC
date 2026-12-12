import XCTest
@testable import LinkCKit

/// The one program a dsh terminal may run is linkC's bundled CLI, `linkc-cli`. On a Mac's disk, which
/// ignores case, a link to `.../MacOS/linkc` opens `linkC`, the app itself: each dsh tab then started a
/// whole linkC, which restored every session, dsh ones included. These run nothing; they only look at files.
final class LinkCCLITests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    /// An executable file at `name` under the test folder, as a stand-in for a program in a bundle.
    @discardableResult
    private func program(_ name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func link(_ name: String, to target: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        return url.path
    }

    private func message(_ error: Error) -> String {
        if case LinkCError.process(let text) = error { return text }
        return String(describing: error)
    }

    // MARK: - validate

    func testALinkToTheCLIIsAcceptedAndItsRealFileIsWhatRuns() throws {
        let cli = try program("linkC.app/Contents/MacOS/linkc-cli")
        let bin = try link("bin/linkc", to: cli)

        let accepted = try LinkCCLI.validate(bin, ownExecutable: nil)

        XCTAssertEqual(URL(fileURLWithPath: accepted).resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: cli).resolvingSymlinksInPath().path)
        XCTAssertEqual((accepted as NSString).lastPathComponent, "linkc-cli")
    }

    /// The bug: `~/.local/bin/linkc` → `.../MacOS/linkc`, which the disk opens as `linkC`, the app.
    func testALinkWhoseCaseFoldsOntoTheAppIsRefused() throws {
        try program("linkC.app/Contents/MacOS/linkC")
        try program("linkC.app/Contents/MacOS/linkc-cli")
        let bin = try link("bin/linkc", to: dir.appendingPathComponent("linkC.app/Contents/MacOS/linkc").path)

        XCTAssertThrowsError(try LinkCCLI.validate(bin, ownExecutable: nil)) { error in
            let text = self.message(error)
            XCTAssertTrue(text.contains(bin), text)
            XCTAssertTrue(text.contains("linkc-cli"), text)
        }
    }

    func testAnyOtherNameIsRefusedEvenWithADifferentCase() throws {
        for name in ["linkc", "linkC", "LINKC-CLI", "linkc-mcp", "linkc-cli.sh"] {
            let path = try program("other-\(UUID().uuidString)/\(name)")
            XCTAssertThrowsError(try LinkCCLI.validate(path, ownExecutable: nil), name)
        }
    }

    /// A file named `linkc-cli` that is the running app's own executable (a hard link) is refused too.
    func testTheRunningAppsOwnExecutableIsRefusedWhateverItIsCalled() throws {
        let app = try program("linkC.app/Contents/MacOS/linkC")
        let hard = dir.appendingPathComponent("elsewhere/linkc-cli")
        try FileManager.default.createDirectory(at: hard.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(atPath: app, toPath: hard.path)

        XCTAssertThrowsError(try LinkCCLI.validate(hard.path, ownExecutable: app)) { error in
            XCTAssertTrue(self.message(error).contains("linkC itself"), self.message(error))
        }
    }

    func testAMissingOrNonExecutableCLIIsRefused() throws {
        XCTAssertThrowsError(try LinkCCLI.validate(dir.appendingPathComponent("nope/linkc-cli").path, ownExecutable: nil))
        let plain = dir.appendingPathComponent("plain/linkc-cli")
        try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: plain, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try LinkCCLI.validate(plain.path, ownExecutable: nil))
    }

    // MARK: - candidates

    /// The CLI beside the running program (in the app's own bundle) comes first, before any link.
    func testTheRunningBundlesOwnCLIComesFirst() {
        let own = URL(fileURLWithPath: "/Apps/linkC.app/Contents/MacOS/linkC")
        XCTAssertEqual(LinkCCLI.candidates(ownExecutable: own, home: "/Users/u"), [
            "/Apps/linkC.app/Contents/MacOS/linkc-cli",
            "/Users/u/.local/bin/linkc",
            "/Applications/linkC.app/Contents/MacOS/linkc-cli",
        ])
        XCTAssertEqual(LinkCCLI.candidates(ownExecutable: nil, home: "/Users/u"), [
            "/Users/u/.local/bin/linkc",
            "/Applications/linkC.app/Contents/MacOS/linkc-cli",
        ])
    }

    /// The installed app's path is listed once when linkC runs from /Applications.
    func testTheInstalledAppsCLIIsListedOnce() {
        let own = URL(fileURLWithPath: "/Applications/linkC.app/Contents/MacOS/linkC")
        XCTAssertEqual(LinkCCLI.candidates(ownExecutable: own, home: "/Users/u"), [
            "/Applications/linkC.app/Contents/MacOS/linkc-cli",
            "/Users/u/.local/bin/linkc",
        ])
    }

    // MARK: - resolve

    func testABadLinkIsPassedOverForTheBundlesCLI() throws {
        try program("linkC.app/Contents/MacOS/linkC")
        let cli = try program("linkC.app/Contents/MacOS/linkc-cli")
        let bad = try link("bin/linkc", to: dir.appendingPathComponent("linkC.app/Contents/MacOS/linkc").path)

        let chosen = try LinkCCLI.resolve(candidates: [bad, cli], ownExecutable: nil)

        XCTAssertEqual(URL(fileURLWithPath: chosen).resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: cli).resolvingSymlinksInPath().path)
    }

    /// With only a bad link, nothing is chosen: no fallback to another program, and the error says why.
    func testOnlyABadLinkRefusesTheLaunchAndSaysWhy() throws {
        try program("linkC.app/Contents/MacOS/linkC")
        let bad = try link("bin/linkc", to: dir.appendingPathComponent("linkC.app/Contents/MacOS/linkc").path)
        let missing = dir.appendingPathComponent("Applications/linkC.app/Contents/MacOS/linkc-cli").path

        XCTAssertThrowsError(try LinkCCLI.resolve(candidates: [bad, missing], ownExecutable: nil)) { error in
            let text = self.message(error)
            XCTAssertTrue(text.contains(bad), text)
            XCTAssertTrue(text.contains("linkC"), text)
        }
    }

    func testNoCandidateAtAllRefusesTheLaunch() {
        XCTAssertThrowsError(try LinkCCLI.resolve(candidates: [dir.appendingPathComponent("a/linkc-cli").path], ownExecutable: nil)) { error in
            XCTAssertTrue(self.message(error).contains("linkc-cli"), self.message(error))
        }
    }

    // MARK: - the descriptor

    func testTheDshDescriptorListsTheValidatedCandidates() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(AgentDescriptor.descriptor(for: .dsh).defaultCandidatePaths,
                       LinkCCLI.candidates(ownExecutable: Bundle.main.executableURL, home: home))
    }

    /// Whatever any agent's candidates point at, the running program itself is never a terminal's program.
    func testTheRunningProgramIsNeverStartedInATerminal() throws {
        let own = try program("linkC.app/Contents/MacOS/linkC")
        let viaLink = try link("bin/claude", to: own)
        XCTAssertNotNil(SelfLaunch.refusal(executable: viaLink, ownExecutable: own))
        XCTAssertNotNil(SelfLaunch.refusal(executable: own, ownExecutable: own))
        XCTAssertNil(SelfLaunch.refusal(executable: try program("bin/codex"), ownExecutable: own))
        XCTAssertNil(SelfLaunch.refusal(executable: own, ownExecutable: nil))
    }

    /// Any executable of an app with linkC's bundle id is refused, under any name, from any process: the
    /// CLI and the tool server are not the app, so "the running program" alone would not catch it.
    func testLinkCsAppIsNeverStartedFromAnyProcess() throws {
        let app = try FakeLinkCApp(in: dir)
        let link = try app.caseFoldingLink(in: dir, named: "codex")

        XCTAssertNotNil(SelfLaunch.refusal(executable: link, ownExecutable: nil))
        XCTAssertNotNil(SelfLaunch.refusal(executable: app.executable.path, ownExecutable: nil))
    }

    func testAnotherAppsExecutableIsNotRefused() throws {
        let other = try FakeLinkCApp(in: dir.appendingPathComponent("other"), bundleIdentifier: "com.example.other")
        XCTAssertNil(SelfLaunch.refusal(executable: other.executable.path, ownExecutable: nil))
    }

    /// The tool server dsh starts must be linkC's own `linkc-mcp`, by the same rules as the CLI.
    func testTheToolServerMustBeLinkCMCP() throws {
        let mcp = try program("linkC.app/Contents/MacOS/linkc-mcp")
        XCTAssertNoThrow(try LinkCCLI.validate(mcp, named: "linkc-mcp", ownExecutable: nil))
        let app = try FakeLinkCApp(in: dir.appendingPathComponent("fake"))
        XCTAssertThrowsError(try LinkCCLI.validate(try app.caseFoldingLink(in: dir, named: "linkc-mcp"),
                                                   named: "linkc-mcp", ownExecutable: nil))
    }
}
