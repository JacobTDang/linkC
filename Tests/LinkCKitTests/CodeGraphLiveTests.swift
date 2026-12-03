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
        CodeGraph(graphsDirectory: graphs, git: GitClient(), run: CodeGraph.liveRunner, resolveGraphify: { [graphify] in graphify })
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
        XCTAssertTrue(query.contains("; edits after that are not in it.\n"), query)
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
        let ambiguous = try ask(.explain(node: "greet"))
        XCTAssertTrue(ambiguous.contains("Ambiguous: 'greet' matches 2 nodes"), ambiguous)
    }

    func testNothingIsWrittenIntoTheRepository() throws {
        _ = try ask(.query(question: "where is greet defined", budget: nil))
        XCTAssertEqual(try runGit(["status", "--porcelain", "--ignored"], in: repo), "")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path).sorted(), [".git", "Sources"])
    }

    func testTheGraphIsReusedUntilTheWorkingTreeChangesThenItIsBuiltAgain() throws {
        _ = try ask(.explain(node: "Greeter"))
        let first = try sidecar()
        Thread.sleep(forTimeInterval: 1.1)
        _ = try ask(.explain(node: "Greeter"))
        XCTAssertEqual(try sidecar(), first, "an unchanged tree is not built again")

        try write("Sources/Other.swift", "struct Other {\n    func wave() {}\n}\n")
        let text = try ask(.explain(node: "Other"))
        XCTAssertTrue(text.contains("Node: Other"), "the new file is in the rebuilt graph: \(text)")
        XCTAssertNotEqual(try sidecar().fingerprint, first.fingerprint)
        XCTAssertGreaterThan(try sidecar().builtAt, first.builtAt)
    }

    func testAFolderThatIsNotARepositoryIsRefused() throws {
        let loose = temp.appendingPathComponent("loose", isDirectory: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        XCTAssertThrowsError(try service().answer(.explain(node: "x"), root: loose.path, graphify: graphify)) {
            XCTAssertTrue($0.localizedDescription.contains("needs a git repository"), $0.localizedDescription)
        }
    }
}
