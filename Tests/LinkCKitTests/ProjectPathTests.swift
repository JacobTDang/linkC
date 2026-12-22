import XCTest
@testable import LinkCKit

final class ProjectPathTests: XCTestCase {
    func testSymlinkResolvesToFolderItself() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-project-path-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let symlink = tempDir.appendingPathComponent("link_to_proj")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        XCTAssertEqual(ProjectPath.canonical(symlink.path), ProjectPath.canonical(realFolder.path))
    }

    func testLowercaseSpellingResolvesToTrueCasePath() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-project-path-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let lower = tempDir.appendingPathComponent("proj").path
        guard FileManager.default.fileExists(atPath: lower) else {
            throw XCTSkip("The volume is case-sensitive; skipping case assertion")
        }

        let canonicalReal = ProjectPath.canonical(realFolder.path)
        XCTAssertTrue(canonicalReal.hasSuffix("/Proj"))
        XCTAssertEqual(ProjectPath.canonical(lower), canonicalReal)
    }

    func testUppercaseSpellingResolvesToTrueCasePath() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-project-path-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let upper = tempDir.appendingPathComponent("PROJ").path
        guard FileManager.default.fileExists(atPath: upper) else {
            throw XCTSkip("The volume is case-sensitive; skipping case assertion")
        }

        let canonicalReal = ProjectPath.canonical(realFolder.path)
        XCTAssertTrue(canonicalReal.hasSuffix("/proj"))
        XCTAssertEqual(ProjectPath.canonical(upper), canonicalReal)
    }

    func testMissingPathReturnsItsStandardizedForm() {
        let missing = "/path/to/nonexistent/./folder/../folder"
        XCTAssertEqual(ProjectPath.canonical(missing), (missing as NSString).standardizingPath)
    }

    // MARK: - The lookups kept for a moment

    private final class Disk: @unchecked Sendable {
        var time: TimeInterval = 100
        var lookups = 0
        var folder: String? = "/real/a"
        func paths() -> CanonicalPaths {
            CanonicalPaths(keepFor: 2, limit: 3, now: { self.time }, resolve: { _ in self.lookups += 1; return self.folder })
        }
    }

    func testAFolderLookedUpAMomentAgoIsNotLookedUpAgain() {
        let disk = Disk(), paths = disk.paths()
        XCTAssertEqual(paths.path("/link/a"), "/real/a")
        disk.time += 1.9
        XCTAssertEqual(paths.path("/link/a"), "/real/a")
        XCTAssertEqual(disk.lookups, 1)
        disk.folder = "/real/moved"
        disk.time += 0.2
        XCTAssertEqual(paths.path("/link/a"), "/real/moved", "a folder that moved is seen once the moment is over")
        XCTAssertEqual(disk.lookups, 2)
    }

    func testAFolderThatIsNotThereIsLookedUpEachTime() {
        let disk = Disk(), paths = disk.paths()
        disk.folder = nil
        XCTAssertNil(paths.path("/new"))
        disk.folder = "/real/new"
        XCTAssertEqual(paths.path("/new"), "/real/new", "a folder made just now counts at once")
    }

    func testTheKeptLookupsAreBounded() {
        let disk = Disk(), paths = disk.paths()
        for name in ["/a", "/b", "/c", "/d"] { _ = paths.path(name) }
        XCTAssertLessThanOrEqual(paths.count, 3)
    }
}
