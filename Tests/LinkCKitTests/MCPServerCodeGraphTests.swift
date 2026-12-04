import XCTest
@testable import LinkCKit

/// `linkc_code_graph` through the MCP server: listed only when the setting is on and Graphify is found, and
/// answered from the graph of the session's own project root.
final class MCPServerCodeGraphTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var fake: FakeGraphify!
    private var builds: FakeBuilds!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-code-graph-\(UUID().uuidString)")
        root = temp.appendingPathComponent("money-printer", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        fake = FakeGraphify()
        builds = FakeBuilds()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func settings(codeGraph: Bool) -> AgentModelSettings {
        var settings = AgentModelSettings.seeded
        settings.setCodeGraphEnabled(codeGraph)
        return settings
    }

    private func server(setting: Bool, graphifyAt: String? = "/fake/graphify", environment: [String: String] = ["LINKC_AGENT": "claude"],
                        buildWait: TimeInterval = 5) -> MCPServer {
        let fake = self.fake!
        let enabled = settings(codeGraph: setting)
        let codeGraph = CodeGraph(
            graphsDirectory: temp.appendingPathComponent("graphs"), git: ScriptedGit(heads: ["13d50ffaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]),
            run: { try fake.run($0, $1, $2, $3, $4) }, processes: builds.processes, resolveGraphify: { graphifyAt }, buildWait: buildWait, pollInterval: 0.001)
        return MCPServer(
            workspaceRoot: root.path, environment: environment, ancestorResolver: { _ in nil },
            modelSettings: { enabled }, sessionResolver: { nil }, usageReaders: [:], kiloModels: { _ in [] },
            modelLists: TestModelLists.none, codeGraph: codeGraph)
    }

    private func rpc(_ server: MCPServer, _ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        return try XCTUnwrap(json["result"] as? [String: Any])
    }

    private func tools(_ server: MCPServer) throws -> [[String: Any]] {
        try XCTUnwrap(try rpc(server, "tools/list")["tools"] as? [[String: Any]])
    }

    private func toolNames(_ server: MCPServer) throws -> [String] {
        try tools(server).compactMap { $0["name"] as? String }
    }

    private func call(_ server: MCPServer, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let result = try rpc(server, "tools/call", ["name": "linkc_code_graph", "arguments": arguments])
        return (((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result["isError"] as? Bool ?? false)
    }

    // MARK: - Listing

    func testTheToolIsListedWhenTheSettingIsOnAndGraphifyIsFound() throws {
        let names = try toolNames(server(setting: true))
        XCTAssertEqual(names.filter { $0 == "linkc_code_graph" }.count, 1)
    }

    func testTheToolIsNotListedWhenTheSettingIsOff() throws {
        XCTAssertFalse(try toolNames(server(setting: false)).contains("linkc_code_graph"))
    }

    func testTheToolIsNotListedWhenGraphifyIsNotFound() throws {
        XCTAssertFalse(try toolNames(server(setting: true, graphifyAt: nil)).contains("linkc_code_graph"))
    }

    func testTurningTheSettingOnAddsExactlyThisToolToTheList() throws {
        let off = try toolNames(server(setting: false))
        let on = try toolNames(server(setting: true))
        XCTAssertEqual(on.filter { !off.contains($0) }, ["linkc_code_graph"])
        XCTAssertEqual(on.count, off.count + 1)
    }

    func testTheDescriptionSaysWhenToUseItAndThatItCanMissCallers() throws {
        let tool = try XCTUnwrap(try tools(server(setting: true)).first { $0["name"] as? String == "linkc_code_graph" })
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("BEFORE grepping or reading files"), description)
        XCTAssertTrue(description.contains("read only the files it names"), description)
        XCTAssertTrue(description.contains("confirm with a search before changing a signature"), description)
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["mode", "question", "node", "from", "to", "budget"])
        let budget = try XCTUnwrap(properties["budget"] as? [String: Any])
        XCTAssertTrue((budget["description"] as? String)?.contains("1 to 8000") == true, "\(budget)")
        let mode = try XCTUnwrap(properties["mode"] as? [String: Any])
        XCTAssertEqual(mode["enum"] as? [String], ["query", "path", "explain", "affected"])
    }

    // MARK: - Calling

    func testACallIsAnsweredFromTheGraphOfTheSessionsRoot() throws {
        let answer = try call(server(setting: true), ["question": "where is greet"])
        XCTAssertFalse(answer.isError, answer.text)
        XCTAssertTrue(answer.text.hasPrefix("Graph of money-printer at 13d50ff, built "), answer.text)
        XCTAssertTrue(answer.text.hasSuffix("; edits since then are not in it.\nNODE greet"), answer.text)
        let build = try XCTUnwrap(builds.started.first)
        XCTAssertEqual(build.graphify, "/fake/graphify")
        XCTAssertEqual(build.root, ProjectPath.canonical(root.path))
    }

    func testEveryModeReachesGraphify() throws {
        let server = server(setting: true)
        _ = try call(server, ["mode": "path", "from": "A", "to": "B"])
        _ = try call(server, ["mode": "affected", "node": "X", "budget": 10])
        XCTAssertEqual(fake.queries.map { Array($0.arguments.prefix(3)) }, [["path", "A", "B"], ["affected", "X", "--graph"]])
    }

    func testAnUnidentifiedCallerMayUseIt() throws {
        let answer = try call(server(setting: true, environment: [:]), ["question": "where is greet"])
        XCTAssertFalse(answer.isError, answer.text)
    }

    func testNoMatchAndAnAmbiguousNameAreNotErrors() throws {
        fake.queryResult = ProcessResult(status: 4, stdout: "No matching nodes found.\n", stderr: "")
        let none = try call(server(setting: true), ["question": "zzz"])
        XCTAssertFalse(none.isError)
        XCTAssertTrue(none.text.hasSuffix("\nNo matching nodes found."), none.text)

        fake.queryResult = ProcessResult(status: 3, stdout: "Ambiguous: 'greet' matches 2 nodes in different files.\n", stderr: "")
        let ambiguous = try call(server(setting: true), ["mode": "explain", "node": "greet"])
        XCTAssertFalse(ambiguous.isError)
        XCTAssertTrue(ambiguous.text.contains("Ambiguous"), ambiguous.text)
    }

    func testAGraphifyFailureIsAnErrorResultWithItsStderr() throws {
        fake.queryResult = ProcessResult(status: 1, stdout: "", stderr: "error: could not load graph")
        let answer = try call(server(setting: true), ["question": "q"])
        XCTAssertTrue(answer.isError)
        XCTAssertTrue(answer.text.hasSuffix("exited 1: error: could not load graph"), answer.text)
    }

    func testABadArgumentIsAnErrorResultAndNothingRuns() throws {
        let missing = try call(server(setting: true), [:])
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.text, "question is required for mode query")
        let unknown = try call(server(setting: true), ["mode": "find", "question": "q"])
        XCTAssertTrue(unknown.isError)
        XCTAssertEqual(fake.calls, [])
    }

    func testABudgetOutsideTheRangeIsAnErrorResultSayingTheRange() throws {
        for budget in [0, 8001, 433_000] {
            let answer = try call(server(setting: true), ["question": "q", "budget": budget])
            XCTAssertTrue(answer.isError, "\(budget)")
            XCTAssertEqual(answer.text, "budget must be a whole number of tokens from 1 to 8000", "\(budget)")
        }
        XCTAssertEqual(fake.calls, [])
    }

    /// A graph still being built is something to say, not a failure: the agent searches meanwhile.
    func testAGraphStillBeingBuiltIsAnAnswerNotAnError() throws {
        builds.endsAtOnce = nil
        let answer = try call(server(setting: true, buildWait: 0), ["question": "q"])
        XCTAssertFalse(answer.isError, answer.text)
        XCTAssertTrue(answer.text.hasPrefix("The code graph for money-printer is being built (started "), answer.text)
        XCTAssertTrue(answer.text.hasSuffix(" ago). Use search for now and call again shortly."), answer.text)
    }

    func testACallWithTheSettingOffSaysWhereToTurnItOn() throws {
        let answer = try call(server(setting: false), ["question": "q"])
        XCTAssertTrue(answer.isError)
        XCTAssertEqual(answer.text, "linkc_code_graph is off. Turn on Code graph in linkC's Settings.")
        XCTAssertEqual(fake.calls, [])
    }

    func testACallWithoutGraphifySaysHowToInstallIt() throws {
        let answer = try call(server(setting: true, graphifyAt: nil), ["question": "q"])
        XCTAssertTrue(answer.isError)
        XCTAssertEqual(answer.text, #"linkc_code_graph needs Graphify, which was not found. Install it with: uv tool install "graphifyy[mcp]""#)
        XCTAssertEqual(fake.calls, [])
    }
}
