import XCTest
@testable import LinkCKit

/// A scripted Graphify: records each command and answers `extract` and the questions from fields. `extract`
/// writes the graph file where `--out` says, as Graphify does.
final class FakeGraphify: @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let cwd: URL?
        let environment: [String: String]
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var extractResult = ProcessResult(status: 0, stdout: "", stderr: "")
    var extractDelay: TimeInterval = 0
    var writesGraph = true
    var extractError: Error?
    var queryResult = ProcessResult(status: 0, stdout: "NODE greet\n", stderr: "")

    var calls: [Call] { lock.withLock { recorded } }
    var extracts: [Call] { calls.filter { $0.arguments.first == "extract" } }
    var queries: [Call] { calls.filter { $0.arguments.first != "extract" } }

    func run(_ executable: String, _ arguments: [String], _ cwd: URL?, _ environment: [String: String], _ timeout: TimeInterval) throws -> ProcessResult {
        lock.withLock { recorded.append(Call(executable: executable, arguments: arguments, cwd: cwd, environment: environment, timeout: timeout)) }
        guard arguments.first == "extract" else { return queryResult }
        if let extractError { throw extractError }
        if extractDelay > 0 { Thread.sleep(forTimeInterval: extractDelay) }
        if writesGraph, let out = arguments.firstIndex(of: "--out").map({ arguments[$0 + 1] }) {
            let graph = URL(fileURLWithPath: out).appendingPathComponent("graphify-out/graph.json")
            try FileManager.default.createDirectory(at: graph.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "{}".write(to: graph, atomically: true, encoding: .utf8)
        }
        return extractResult
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

final class CodeGraphServiceTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var graphs: URL!
    private let head = "13d50ffaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let graphify = "/fake/graphify"
    private var fake: FakeGraphify!
    private var clock: Clock!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-code-graph-\(UUID().uuidString)")
        root = temp.appendingPathComponent("money-printer", isDirectory: true)
        graphs = temp.appendingPathComponent("graphs", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        fake = FakeGraphify()
        clock = Clock(Date(timeIntervalSince1970: 1_000_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func codeGraph(git: ScriptedGit, buildTimeout: TimeInterval = 300) -> CodeGraph {
        let fake = self.fake!
        let clock = self.clock!
        return CodeGraph(
            graphsDirectory: graphs, git: git, run: { try fake.run($0, $1, $2, $3, $4) },
            resolveGraphify: { "/fake/graphify" }, now: { clock.now }, buildTimeout: buildTimeout, queryTimeout: 60)
    }

    private func location() -> CodeGraphLocation { CodeGraphLocation(root: root.path, graphsDirectory: graphs) }

    private func ask(_ service: CodeGraph, _ request: CodeGraphRequest = .explain(node: "greet")) throws -> String {
        try service.answer(request, root: root.path, graphify: graphify)
    }

    // MARK: - Building

    func testTheFirstCallBuildsTheGraphThenAsksIt() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        let text = try ask(service, .query(question: "where is greet", budget: nil))

        let folder = location().directory
        XCTAssertEqual(fake.calls.map(\.arguments), [
            ["extract", root.path, "--code-only", "--out", folder.path],
            ["query", "where is greet", "--graph", location().graph.path]
        ])
        let build = try XCTUnwrap(fake.extracts.first)
        XCTAssertEqual(build.executable, graphify)
        XCTAssertEqual(build.environment, ["GRAPHIFY_BACKEND": "none"])
        XCTAssertEqual(build.cwd, folder)
        XCTAssertEqual(build.timeout, 300)
        let query = try XCTUnwrap(fake.queries.first)
        XCTAssertEqual(query.environment, [:])
        XCTAssertEqual(query.cwd, folder)
        XCTAssertEqual(query.timeout, 60)
        XCTAssertEqual(text, "Graph of money-printer at 13d50ff, built 0s ago; edits after that are not in it.\nNODE greet")
    }

    func testTheSidecarRecordsTheRootTheHeadTheWorkingTreeAndWhenItWasBuilt() throws {
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"])))
        let sidecar = try XCTUnwrap(try CodeGraphSidecar.read(at: location().sidecar))
        XCTAssertEqual(sidecar.root, root.path)
        XCTAssertEqual(sidecar.head, head)
        XCTAssertEqual(sidecar.builtAt, clock.now)
        XCTAssertEqual(sidecar.fingerprint.count, 64)
    }

    func testNothingIsWrittenIntoTheProject() throws {
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testAFreshGraphIsAskedWithoutABuildAndTheHeaderSaysHowOldItIs() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        clock.now = clock.now.addingTimeInterval(240)
        let text = try ask(service)

        XCTAssertEqual(fake.extracts.count, 1)
        XCTAssertEqual(fake.queries.count, 2)
        XCTAssertTrue(text.hasPrefix("Graph of money-printer at 13d50ff, built 4m ago;"), text)
    }

    func testANewHeadRebuildsTheGraph() throws {
        let git = ScriptedGit(heads: [head, head, "9999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"])
        let service = codeGraph(git: git)
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 1)
        let text = try ask(service)
        XCTAssertEqual(fake.extracts.count, 2)
        XCTAssertTrue(text.hasPrefix("Graph of money-printer at 9999999, built 0s ago;"), text)
    }

    func testANewlyModifiedFileRebuildsTheGraph() throws {
        let git = ScriptedGit(heads: [head], statuses: ["", "", " M a.swift"])
        let service = codeGraph(git: git)
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 1)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 2)
    }

    /// The status of an already modified file does not change when it is edited again, so its size and time do the telling.
    func testEditingAnAlreadyModifiedFileRebuildsTheGraph() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 1)

        try "a longer line".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 2)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)],
                                              ofItemAtPath: root.appendingPathComponent("a.swift").path)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 3)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 3)
    }

    /// Git lists a new folder as one `?? folder/` line, however many files it holds and whichever is edited.
    func testEditingAFileInAnUntrackedFolderRebuildsTheGraph() throws {
        let folder = root.appendingPathComponent("Feature", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "a".write(to: folder.appendingPathComponent("x.swift"), atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["?? Feature/"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 1)

        // In place, so the folder's own modification time stays as it was.
        let file = try FileHandle(forWritingTo: folder.appendingPathComponent("x.swift"))
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data("a longer line".utf8))
        try file.close()
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 2)
    }

    func testAModifiedFileThatWasDeletedIsStampedAsMissingNotAnError() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" D gone.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 1)
    }

    /// `git status --porcelain` names files from the repository's top, whatever folder it runs in.
    func testARootInsideARepositoryStampsTheModifiedFilesFromTheRepositoryTop() throws {
        let package = root.appendingPathComponent("pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try "a".write(to: package.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M pkg/b.swift"]))
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        XCTAssertEqual(fake.extracts.count, 1)

        try "a longer line".write(to: package.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        XCTAssertEqual(fake.extracts.count, 2)
    }

    func testAGraphWhoseSidecarCannotBeReadIsBuiltAgain() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        try "not json".write(to: location().sidecar, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 2)
        XCTAssertNotNil(try CodeGraphSidecar.read(at: location().sidecar))
    }

    func testTwoCallersAtOnceBuildTheGraphOnceAndBothAreAnswered() throws {
        fake.extractDelay = 0.3
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        let outcomes = LockedBox<[Result<String, any Error>]>([])
        let lock = NSLock()
        let (rootPath, graphifyPath) = (root.path, graphify)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let outcome = Result { try service.answer(.explain(node: "greet"), root: rootPath, graphify: graphifyPath) }
            lock.withLock { outcomes.value.append(outcome) }
        }
        XCTAssertEqual(outcomes.value.count, 2)
        for outcome in outcomes.value { XCTAssertNoThrow(try outcome.get()) }
        XCTAssertEqual(fake.extracts.count, 1)
        XCTAssertEqual(fake.queries.count, 2)
    }

    // MARK: - What cannot be answered

    func testAFolderOutsideAGitRepositoryIsRefusedBeforeAnythingRuns() throws {
        let loose = temp.appendingPathComponent("loose", isDirectory: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        XCTAssertThrowsError(try codeGraph(git: ScriptedGit(heads: [head])).answer(.explain(node: "x"), root: loose.path, graphify: graphify)) {
            XCTAssertEqual($0.localizedDescription, "linkc_code_graph needs a git repository, and \(loose.path) is not in one")
        }
        XCTAssertEqual(fake.calls, [])
    }

    func testABuildThatFailsIsAnErrorNamingTheCommandAndStderrAndNoGraphIsAsked() throws {
        fake.extractResult = ProcessResult(status: 1, stdout: "", stderr: "error: path not found: /x\n")
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        XCTAssertThrowsError(try ask(service)) {
            let message = $0.localizedDescription
            XCTAssertTrue(message.hasPrefix("could not build the code graph: `GRAPHIFY_BACKEND=none /fake/graphify extract \(root.path) --code-only --out "), message)
            XCTAssertTrue(message.hasSuffix(" exited 1: error: path not found: /x"), message)
        }
        XCTAssertEqual(fake.queries.count, 0)
    }

    /// An earlier graph must not answer for a build that failed: the failed build removes the record that vouched for it.
    func testAFailedRebuildNeverAnswersFromTheEarlierGraph() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head, "9999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]))
        _ = try ask(service)
        fake.extractResult = ProcessResult(status: 1, stdout: "", stderr: "boom")
        XCTAssertThrowsError(try ask(service))
        XCTAssertEqual(fake.queries.count, 1, "only the first call's question was asked")

        fake.extractResult = ProcessResult(status: 0, stdout: "", stderr: "")
        _ = try ask(service)
        XCTAssertEqual(fake.extracts.count, 3, "the next call builds again")
    }

    func testABuildThatExitsCleanlyButWritesNoGraphIsAnError() {
        fake.writesGraph = false
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertTrue($0.localizedDescription.contains("wrote no graph"), $0.localizedDescription)
        }
    }

    func testABuildThatTimesOutNamesTheCommandAndTheTime() {
        fake.extractError = ProcessRunnerError.timedOut(seconds: 300)
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            let message = $0.localizedDescription
            XCTAssertTrue(message.hasPrefix("could not build the code graph: `GRAPHIFY_BACKEND=none /fake/graphify extract"), message)
            XCTAssertTrue(message.hasSuffix("did not finish within 300 seconds"), message)
        }
    }

    func testAQuestionGraphifyFailsOnIsAnErrorWithItsStderr() {
        fake.queryResult = ProcessResult(status: 1, stdout: "", stderr: "error: could not load graph")
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertTrue($0.localizedDescription.hasSuffix(" exited 1: error: could not load graph"), $0.localizedDescription)
        }
    }

    func testAnAmbiguousNameComesBackAsTheAnswer() throws {
        fake.queryResult = ProcessResult(status: 3, stdout: "Ambiguous: 'greet' matches 2 nodes in different files.\n", stderr: "")
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertTrue(text.hasSuffix("\nAmbiguous: 'greet' matches 2 nodes in different files."), text)
    }

    func testAGitFailureIsAnErrorNotABuildFromNothing() {
        let git = ScriptedGit(heads: [head])
        git.error = LinkCError.process("git rev-parse HEAD exited 128: fatal: ambiguous argument 'HEAD'")
        XCTAssertThrowsError(try ask(codeGraph(git: git))) {
            XCTAssertTrue($0.localizedDescription.contains("ambiguous argument 'HEAD'"), $0.localizedDescription)
        }
        XCTAssertEqual(fake.calls, [])
    }
}
