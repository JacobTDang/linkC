import CryptoKit
import XCTest
@testable import LinkCKit

final class BrowserFilesTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-browsers-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var files: BrowserFiles { BrowserFiles(directory: directory) }

    func testTheFileIsNamedByTheSHA256OfTheRepositoryRoot() {
        let hex = SHA256.hash(data: Data("/repo".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(files.file(for: "/repo"), directory.appendingPathComponent("\(hex).json"))
    }

    func testAWrittenFileReadsBackWithItsRootAndPort() throws {
        try files.write(BrowserFile(root: "/repo", port: 43117))

        XCTAssertEqual(try files.read(root: "/repo"), BrowserFile(root: "/repo", port: 43117))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: files.file(for: "/repo"))) as? [String: Any]
        XCTAssertEqual(json?["root"] as? String, "/repo")
        XCTAssertEqual(json?["port"] as? Int, 43117)
    }

    func testNoFileReadsAsNil() throws {
        XCTAssertNil(try files.read(root: "/repo"))
    }

    func testACorruptFileThrowsNamingIt() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: files.file(for: "/repo"))

        XCTAssertThrowsError(try files.read(root: "/repo")) { error in
            XCTAssertTrue("\(error)".contains(files.file(for: "/repo").path), "\(error)")
        }
    }

    func testRemoveDeletesTheFileAndAMissingOneIsFine() throws {
        try files.write(BrowserFile(root: "/repo", port: 1))
        try files.remove(root: "/repo")
        try files.remove(root: "/repo")

        XCTAssertNil(try files.read(root: "/repo"))
    }

    func testPruningRemovesEveryFileWhosePortDoesNotAnswer() async throws {
        try files.write(BrowserFile(root: "/live", port: 1))
        try files.write(BrowserFile(root: "/dead", port: 2))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent("junk.json"))

        let removed = try await files.prune(answers: { $0 == 1 })

        XCTAssertEqual(removed.sorted(), ["/dead", directory.appendingPathComponent("junk.json").path])
        XCTAssertNotNil(try files.read(root: "/live"))
        XCTAssertNil(try files.read(root: "/dead"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("junk.json").path))
    }

    /// A file written again while its old port was being checked holds a live browser: it stays.
    func testPruningKeepsAFileRewrittenWhileItsPortWasChecked() async throws {
        try files.write(BrowserFile(root: "/repo", port: 1))
        let files = self.files

        let removed = try await files.prune(answers: { port in
            do { try files.write(BrowserFile(root: "/repo", port: 2)) } catch { XCTFail("\(error)") }
            return port == 2
        })

        XCTAssertEqual(removed, [])
        XCTAssertEqual(try files.read(root: "/repo"), BrowserFile(root: "/repo", port: 2))
    }

    /// One removed while its port was checked is not counted as removed by the prune.
    func testPruningSkipsAFileRemovedWhileItsPortWasChecked() async throws {
        try files.write(BrowserFile(root: "/repo", port: 1))
        let files = self.files

        let removed = try await files.prune(answers: { _ in
            do { try files.remove(root: "/repo") } catch { XCTFail("\(error)") }
            return false
        })

        XCTAssertEqual(removed, [])
    }
}

final class AgentBrowserInstallTests: XCTestCase {
    func testAgentBrowserIsFoundInTheFirstPathFolderThatHasItAsAnExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-ab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let plain = root.appendingPathComponent("plain")
        let bin = root.appendingPathComponent("bin")
        for dir in [plain, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("not executable".utf8).write(to: plain.appendingPathComponent("agent-browser"))
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("agent-browser"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("agent-browser").path)

        XCTAssertEqual(AgentBrowserInstall.locate(inPath: "\(root.appendingPathComponent("none").path):\(plain.path):\(bin.path)"),
                       bin.appendingPathComponent("agent-browser").path)
        XCTAssertNil(AgentBrowserInstall.locate(inPath: plain.path))
        XCTAssertNil(AgentBrowserInstall.locate(inPath: ""))
    }
}
