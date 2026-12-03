import XCTest
@testable import LinkCKit

/// Graphify for real, on a tiny repository made in a temp folder. Skipped where Graphify is not installed.
final class CodeGraphLiveTests: XCTestCase {
    private var temp: URL!
    private var repo: URL!
    private var graphs: URL!
    private var graphify: String!

    override func setUpWithError() throws {
        guard let installed = Graphify.resolve() else { throw XCTSkip("graphify is not installed") }
        graphify = installed
        temp = URL(fileURLWithPath: ProjectPath.canonical(
            FileManager.default.temporaryDirectory.appendingPathComponent("linkc-live-graph-\(UUID().uuidString)").path))
        repo = temp.appendingPathComponent("fixture", isDirectory: true)
        graphs = temp.appendingPathComponent("graphs", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try write("Sources/Greeter.swift", """
        struct Greeter {
            func greet(_ name: String) -> String {
                return Formatter().shout("hello " + name)
            }
        }

        struct Formatter {
            func shout(_ text: String) -> String {
                return text.uppercased()
            }
        }
        """)
        try write("Sources/App.swift", """
        func run() {
            let g = Greeter()
            print(g.greet("world"))
        }
        """)
        try runGit(["init", "-q"], in: repo)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)
    }

    override func tearDownWithError() throws {
        if let temp { try? FileManager.default.removeItem(at: temp) }
    }

    private func write(_ path: String, _ text: String) throws {
        try text.write(to: repo.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    private func service() -> CodeGraph {
        CodeGraph(graphsDirectory: graphs, git: GitClient(), run: CodeGraph.liveRunner, processes: .live, resolveGraphify: { [graphify] in graphify })
    }

    private func ask(_ request: CodeGraphRequest) throws -> String {
        try service().answer(request, root: repo.path, graphify: graphify)
    }

    private func sidecar() throws -> CodeGraphSidecar {
        try XCTUnwrap(try CodeGraphSidecar.read(at: CodeGraphLocation(root: repo.path, graphsDirectory: graphs).sidecar))
    }

    func testEveryModeAnswersFromTheGraphOfTheRepository() throws {
        let head = try runGit(["rev-parse", "--short=7", "HEAD"], in: repo)

        let query = try ask(.query(question: "where is greet defined", budget: 1000))
        XCTAssertTrue(query.hasPrefix("Graph of fixture at \(head), built "), query)
        XCTAssertTrue(query.contains("; edits since then are not in it.\n"), query)
        XCTAssertTrue(query.contains("Sources/Greeter.swift"), query)

        let explain = try ask(.explain(node: "Greeter"))
        XCTAssertTrue(explain.contains("Node: Greeter"), explain)
        XCTAssertTrue(explain.contains("run()"), "the caller of Greeter: \(explain)")

        let path = try ask(.path(from: "greet", to: "shout"))
        XCTAssertTrue(path.contains("Shortest path"), path)

        let affected = try ask(.affected(node: "Greeter"))
        XCTAssertTrue(affected.contains("run()"), affected)
    }

    func testNoMatchAndAnAmbiguousNameAreAnswers() throws {
        let none = try ask(.explain(node: "NoSuchThing"))
        XCTAssertTrue(none.contains("No node matching 'NoSuchThing' found."), none)

        try write("Sources/Other.swift", "struct Other {\n    func greet(_ name: String) -> String { name }\n}\n")
        let ambiguous = try askOnceRebuilt(.explain(node: "greet"))
        XCTAssertTrue(ambiguous.contains("Ambiguous: 'greet' matches 2 nodes"), ambiguous)
    }

    func testNothingIsWrittenIntoTheRepository() throws {
        _ = try ask(.query(question: "where is greet defined", budget: nil))
        XCTAssertEqual(try runGit(["status", "--porcelain", "--ignored"], in: repo), "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path).sorted(), [".git", "Sources"])
    }

    /// Asks until the answer no longer says the graph is being rebuilt: the rebuild runs on its own.
    private func askOnceRebuilt(_ request: CodeGraphRequest) throws -> String {
        let deadline = Date().addingTimeInterval(90)
        while true {
            let text = try ask(request)
            if !text.contains("It is being rebuilt") { return text }
            guard Date() < deadline else { throw LinkCError.process("the rebuild of the graph did not finish within 90 seconds; the last answer was: \(text)") }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    func testTheGraphIsReusedUntilTheWorkingTreeChangesThenItIsAnsweredFromWhileItIsBuiltAgain() throws {
        _ = try ask(.explain(node: "Greeter"))
        let first = try sidecar()
        XCTAssertEqual(first.fingerprint, "", "a clean tree has no fingerprint")
        Thread.sleep(forTimeInterval: 1.1)
        _ = try ask(.explain(node: "Greeter"))
        XCTAssertEqual(try sidecar(), first, "an unchanged tree is not built again")

        try write("Sources/Other.swift", "struct Other {\n    func wave() {}\n}\n")
        let behind = try ask(.explain(node: "Greeter"))
        XCTAssertTrue(behind.hasPrefix("Graph of fixture at"), behind)
        XCTAssertTrue(behind.contains("It is being rebuilt; ask again shortly.\n"), "the graph in use answers at once: \(behind)")

        let text = try askOnceRebuilt(.explain(node: "Other"))
        XCTAssertTrue(text.contains("Node: Other"), "the new file is in the rebuilt graph: \(text)")
        XCTAssertTrue(text.contains(" plus uncommitted changes, built "), text)
        XCTAssertNotEqual(try sidecar().fingerprint, first.fingerprint)
        XCTAssertGreaterThan(try sidecar().builtAt, first.builtAt)
        XCTAssertEqual(try sidecar().graphifyVersion, "graphify \(try graphifyVersion())")
    }

    func testABuildLeavesOnlyTheGraphAndItsRecordsInItsFolder() throws {
        _ = try ask(.explain(node: "Greeter"))
        let folder = CodeGraphLocation(root: repo.path, graphsDirectory: graphs).directory
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["build.lock", "graphify-out", "sidecar.json"])
    }

    func testEditingAFileGraphifyDoesNotReadDoesNotBuildAgain() throws {
        _ = try ask(.explain(node: "Greeter"))
        let first = try sidecar()
        try write("NOTES.md", "one\n")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".omc"), withIntermediateDirectories: true)
        try write(".omc/state.json", "{}")
        _ = try ask(.explain(node: "Greeter"))
        try write("NOTES.md", "two\n")
        try write(".omc/state.json", "{\"a\": 1}")
        let text = try ask(.explain(node: "Greeter"))
        XCTAssertEqual(try sidecar(), first)
        XCTAssertFalse(text.contains("being rebuilt"), text)
    }

    private func graphifyVersion() throws -> String {
        let result = try CodeGraph.liveRunner(graphify, ["--version"], nil, [:], 10)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "graphify ", with: "")
    }

    func testAFolderThatIsNotARepositoryIsRefused() throws {
        let loose = temp.appendingPathComponent("loose", isDirectory: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        XCTAssertThrowsError(try service().answer(.explain(node: "x"), root: loose.path, graphify: graphify)) {
            XCTAssertTrue($0.localizedDescription.contains("needs a git repository"), $0.localizedDescription)
        }
    }
}
