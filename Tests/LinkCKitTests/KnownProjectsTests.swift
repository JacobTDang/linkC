import XCTest
@testable import LinkCKit

final class KnownProjectsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-known-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func project(_ path: String, _ sessions: [KnownProject.OpenSession] = []) -> KnownProject {
        KnownProject(path: path, sessions: sessions)
    }

    // MARK: - The file

    func testTheFileRoundTrips() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        let projects = [
            project("/p/money-printer", [KnownProject.OpenSession(id: "S1", agent: "claude", activity: .idle)]),
            project("/p/nemo_ib", [KnownProject.OpenSession(id: "S2", agent: "codex", activity: .busy)])
        ]
        try file.write(projects)
        XCTAssertEqual(try file.read(), projects)
    }

    func testASessionsRowDetailsRoundTrip() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        let open = KnownProject.OpenSession(id: "S1", agent: "claude", activity: .busy, title: "Fix glyphs",
                                            state: "working", since: "2026-09-21T14:13:20Z", model: "claude-opus-5-5",
                                            worker: true, action: "Running tests…")
        try file.write([project("/p/a", [open])])
        XCTAssertEqual(try file.read().first?.sessions, [open])
    }

    func testTheFirstHandDetailsRoundTrip() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        let open = KnownProject.OpenSession(id: "S1", agent: "codex", activity: .busy, contextPercent: 41, step: "$ make",
                                            subagentSteps: [.init(name: "Review", step: nil)])
        try file.write([project("/p/a", [open])])
        XCTAssertEqual(try file.read().first?.sessions, [open])
    }

    /// An older app, or a server reading a file such an app wrote, has no row details.
    func testAFileWithoutRowDetailsStillReads() throws {
        let url = dir.appendingPathComponent("projects.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"projects":[{"path":"/p/a","sessions":[{"id":"S1","agent":"codex","activity":"idle"}]}]}"#.utf8)
            .write(to: url)
        let open = try XCTUnwrap(try KnownProjectsFile(url: url).read().first?.sessions.first)
        XCTAssertEqual(open, KnownProject.OpenSession(id: "S1", agent: "codex", activity: .idle))
        XCTAssertNil(open.title)
        XCTAssertNil(open.since)
    }

    /// A terminal the user started an agent in is a session too; the mark tells a reader it is not one linkC picks.
    func testAnAdoptedSessionRoundTrips() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        let open = KnownProject.OpenSession(id: "T1", agent: "claude", activity: .idle, adopted: true)
        try file.write([project("/p/a", [open])])
        XCTAssertEqual(try file.read().first?.sessions, [open])
        XCTAssertEqual(try file.read().first?.sessions.first?.adopted, true)
    }

    /// A file an older app wrote has no `adopted`: its sessions read as launched.
    func testAFileWithoutTheAdoptedMarkStillReads() throws {
        let url = dir.appendingPathComponent("projects.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"projects":[{"path":"/p/a","sessions":[{"id":"S1","agent":"claude","activity":"busy","worker":true}]}]}"#.utf8)
            .write(to: url)
        let open = try XCTUnwrap(try KnownProjectsFile(url: url).read().first?.sessions.first)
        XCTAssertNil(open.adopted)
        XCTAssertEqual(open.worker, true)
    }

    /// Each agent's plan limits are written beside the projects, keyed by agent, and the projects
    /// still read.
    func testTheLimitsAreWrittenBesideTheProjects() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        let limits = ["codex": [KnownLimit(label: "5h", percent: 74, resets: "2026-09-21T15:13:20Z")]]
        try file.write([project("/p/a")], limits: limits)
        XCTAssertEqual(try file.writtenLimits(), limits)
        XCTAssertEqual(try file.read(), [project("/p/a")])
    }

    /// With no limits known, the file has no `limits` key, as a file an older app wrote has none.
    func testWithNoLimitsKnownTheFileHasNoLimitsKey() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        try file.write([project("/p/a")])
        XCTAssertEqual(try file.writtenLimits(), [:])
        XCTAssertFalse(try String(contentsOf: file.url, encoding: .utf8).contains("limits"), "no limits, no key")
    }

    func testAMissingFileMeansLinkCIsNotRunning() {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        XCTAssertThrowsError(try file.read()) { error in
            XCTAssertEqual(error as? KnownProjectsError, .linkCNotRunning)
        }
    }

    func testAnUnreadableFileIsAnErrorNotAnEmptyList() throws {
        let url = dir.appendingPathComponent("projects.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertThrowsError(try KnownProjectsFile(url: url).read()) { error in
            guard case .unreadable = error as? KnownProjectsError else {
                return XCTFail("expected unreadable, got \(error)")
            }
        }
    }

    func testRemovingTheFileThenReadingSaysLinkCIsNotRunning() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        try file.write([project("/p/a")])
        try file.remove()
        try file.remove()
        XCTAssertThrowsError(try file.read()) { XCTAssertEqual($0 as? KnownProjectsError, .linkCNotRunning) }
    }

    func testAnAgentThisBuildDoesNotKnowStillReads() throws {
        let file = KnownProjectsFile(url: dir.appendingPathComponent("projects.json"))
        try file.write([project("/p/a", [KnownProject.OpenSession(id: "S1", agent: "future-agent", activity: .idle)])])
        let read = try file.read()
        XCTAssertEqual(read.first?.sessions.first?.agent, "future-agent")
        XCTAssertNil(read.first?.sessions.first?.agentKind)
    }

    func testTheNameIsTheFolderName() {
        XCTAssertEqual(project("/Users/j/Projects/nemo_ib").name, "nemo_ib")
    }

    // MARK: - Resolving a project argument

    private let known = [
        KnownProject(path: "/p/money-printer", sessions: []),
        KnownProject(path: "/p/nemo_ib", sessions: []),
        KnownProject(path: "/q/api", sessions: []),
        KnownProject(path: "/r/api", sessions: [])
    ]

    func testANameMatchesIgnoringCase() throws {
        XCTAssertEqual(try ProjectRef.resolve("NEMO_IB", among: known, caller: "/p/money-printer").path, "/p/nemo_ib")
    }

    func testAFullPathMatches() throws {
        XCTAssertEqual(try ProjectRef.resolve("/p/nemo_ib", among: known, caller: "/p/money-printer").path, "/p/nemo_ib")
    }

    func testAPathWithATrailingSlashMatches() throws {
        XCTAssertEqual(try ProjectRef.resolve("/p/nemo_ib/", among: known, caller: "/p/money-printer").path, "/p/nemo_ib")
    }

    func testAnUnknownNameListsTheKnownNamesOtherThanTheCallers() {
        XCTAssertThrowsError(try ProjectRef.resolve("nope", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .unknown("nope", known: ["api", "api", "nemo_ib"]))
        }
    }

    func testAnUnknownPathIsRefused() {
        XCTAssertThrowsError(try ProjectRef.resolve("/p/elsewhere", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .unknown("/p/elsewhere", known: ["api", "api", "nemo_ib"]))
        }
    }

    func testANameTwoFoldersShareListsTheirPaths() {
        XCTAssertThrowsError(try ProjectRef.resolve("api", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .ambiguous("api", paths: ["/q/api", "/r/api"]))
        }
    }

    func testTheCallersOwnProjectIsRefusedByName() {
        XCTAssertThrowsError(try ProjectRef.resolve("money-printer", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .own("money-printer"))
        }
    }

    func testTheCallersOwnProjectIsRefusedByPath() {
        XCTAssertThrowsError(try ProjectRef.resolve("/p/money-printer", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .own("/p/money-printer"))
        }
    }

    func testANameSharedWithTheCallersOwnFolderGoesToTheOtherOne() throws {
        let projects = [KnownProject(path: "/p/api", sessions: []), KnownProject(path: "/q/api", sessions: [])]
        XCTAssertEqual(try ProjectRef.resolve("api", among: projects, caller: "/p/api").path, "/q/api")
    }

    func testAnEmptyReferenceIsRefused() {
        XCTAssertThrowsError(try ProjectRef.resolve("  ", among: known, caller: "/p/money-printer")) { error in
            XCTAssertEqual(error as? ProjectRefError, .unknown("", known: ["api", "api", "nemo_ib"]))
        }
    }

    func testEachRefusalSaysWhatToDo() {
        XCTAssertEqual(ProjectRefError.own("x").errorDescription, "\"x\" is this project. Use the tool without project.")
        XCTAssertEqual(ProjectRefError.ambiguous("api", paths: ["/q/api", "/r/api"]).errorDescription,
                       "\"api\" names more than one project: /q/api, /r/api. Pass the full path.")
        XCTAssertEqual(ProjectRefError.unknown("nope", known: ["nemo_ib"]).errorDescription,
                       "No project \"nope\" is known to linkC. Known projects: nemo_ib.")
        XCTAssertEqual(ProjectRefError.unknown("nope", known: []).errorDescription,
                       "No project \"nope\" is known to linkC. No other project is known.")
        XCTAssertEqual(KnownProjectsError.linkCNotRunning.errorDescription,
                       "linkC isn't running, so other projects can't be reached.")
    }
}
