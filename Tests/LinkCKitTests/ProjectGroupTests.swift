import XCTest
@testable import LinkCKit

final class ProjectGroupTests: XCTestCase {
    func testEmptySessionsReturnsEmptyGroups() {
        let groups = ProjectGroup.group(sessions: [])
        XCTAssertTrue(groups.isEmpty)
    }

    func testMultipleSessionsWithDifferentCwdsCreateDistinctGroupsInEncounterOrder() {
        let s1 = Session(id: "s1", cwd: "/projects/alpha", title: "Alpha")
        let s2 = Session(id: "s2", cwd: "/projects/beta", title: "Beta")
        let s3 = Session(id: "s3", cwd: "/projects/gamma", title: "Gamma")

        let groups = ProjectGroup.group(sessions: [s1, s2, s3])
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].workspacePath, "/projects/alpha")
        XCTAssertEqual(groups[0].id, "/projects/alpha")
        XCTAssertEqual(groups[0].title, "Alpha")
        XCTAssertEqual(groups[0].sessions, [s1])

        XCTAssertEqual(groups[1].workspacePath, "/projects/beta")
        XCTAssertEqual(groups[1].id, "/projects/beta")
        XCTAssertEqual(groups[1].title, "Beta")
        XCTAssertEqual(groups[1].sessions, [s2])

        XCTAssertEqual(groups[2].workspacePath, "/projects/gamma")
        XCTAssertEqual(groups[2].id, "/projects/gamma")
        XCTAssertEqual(groups[2].title, "Gamma")
        XCTAssertEqual(groups[2].sessions, [s3])
    }

    func testMultipleSessionsWithIdenticalStandardizedCwdAreMerged() {
        let s1 = Session(id: "s1", cwd: "/path/to/./dir", title: "Dir One")
        let s2 = Session(id: "s2", cwd: "/path/to/dir", title: "Dir Two")
        let s3 = Session(id: "s3", cwd: "/path/to/dir/", title: "Dir Three")

        let groups = ProjectGroup.group(sessions: [s1, s2, s3])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].workspacePath, "/path/to/dir")
        XCTAssertEqual(groups[0].id, "/path/to/dir")
        XCTAssertEqual(groups[0].title, "Dir One")
        XCTAssertEqual(groups[0].sessions, [s1, s2, s3])
    }

    func testGroupTitleDefaultsToFirstSessionTitleOrPathBasename() {
        // Defaults to first session title if present
        let s1 = Session(id: "s1", cwd: "/workspace/my-app", title: "App Title")
        let s2 = Session(id: "s2", cwd: "/workspace/my-app", title: "Worker")
        let g1 = ProjectGroup.group(sessions: [s1, s2])
        XCTAssertEqual(g1.first?.title, "App Title")

        // Falls back to path basename if first session title is empty
        let sEmpty = Session(id: "s3", cwd: "/workspace/backend-api", title: "")
        let g2 = ProjectGroup.group(sessions: [sEmpty])
        XCTAssertEqual(g2.first?.title, "backend-api")

        // Direct initialization with explicit title
        let gExplicit = ProjectGroup(workspacePath: "/workspace/custom", title: "Custom Title")
        XCTAssertEqual(gExplicit.title, "Custom Title")

        // Direct initialization without title falls back to path basename
        let gBasename = ProjectGroup(workspacePath: "/workspace/tooling")
        XCTAssertEqual(gBasename.title, "tooling")
    }

    func testEquatableConformance() {
        let s1 = Session(id: "s1", cwd: "/workspace/demo", title: "Demo")
        let g1 = ProjectGroup(workspacePath: "/workspace/demo", title: "Demo", sessions: [s1])
        let g2 = ProjectGroup(workspacePath: "/workspace/demo", title: "Demo", sessions: [s1])
        let g3 = ProjectGroup(workspacePath: "/workspace/demo2", title: "Demo", sessions: [s1])

        XCTAssertEqual(g1, g2)
        XCTAssertNotEqual(g1, g3)
    }

    func testSessionsWithSymlinksAndCaseDifferencesFormOneProjectGroup() throws {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("linkc-group-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realFolder = tempDir.appendingPathComponent("Proj")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        let symlink = tempDir.appendingPathComponent("link_to_proj")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFolder)

        let lower = tempDir.appendingPathComponent("proj").path

        let s1 = Session(id: "s1", cwd: realFolder.path, title: "Dir One")
        let s2 = Session(id: "s2", cwd: symlink.path, title: "Dir Two")
        let s3 = Session(id: "s3", cwd: lower, title: "Dir Three")

        let groups = ProjectGroup.group(sessions: [s1, s2, s3])
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].sessions, [s1, s2, s3])
    }
}
