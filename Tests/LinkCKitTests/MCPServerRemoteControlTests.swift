import XCTest
@testable import LinkCKit

final class MCPServerRemoteControlTests: XCTestCase {
    private var tempDir: URL!
    private var requestStore: OpenRequestStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-rc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        requestStore = OpenRequestStore(directory: tempDir.appendingPathComponent("remote-control-requests"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    /// A fake linkC on a simulated clock. Each time the tool waits, the clock moves on and linkC answers the
    /// request once `answerAt` has come, recording it as it found it.
    private final class World: @unchecked Sendable {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        lazy var clock = start
        var answer: OpenResult?
        var answerAt: TimeInterval = 0
        var seen: OpenRequest?
        /// Runs each time the tool reads the clock.
        var onNow: (World) -> Void = { _ in }
        /// Takes the request away without answering it, as linkC does the moment it acts on one.
        var takes = false
    }

    private func wait(_ world: World, store: OpenRequestStore) -> MCPServer.HandoffAnswerWait {
        MCPServer.HandoffAnswerWait(
            timeout: RemoteControl.answerTimeout,
            now: { world.onNow(world); return world.clock },
            sleep: { seconds in
                world.clock += seconds
                guard let request = store.pending().first else { return }
                if world.seen == nil { world.seen = request }
                if world.takes { _ = try? store.withdraw(request.id) }
                if let answer = world.answer, world.clock.timeIntervalSince(world.start) >= world.answerAt {
                    try? store.answer(request.id, with: answer)
                }
            })
    }

    private func makeServer(session: String? = "caller-sess-1", world: World = World(), agent: String? = "claude") -> MCPServer {
        var env: [String: String] = [:]
        if let agent { env["LINKC_AGENT"] = agent }
        if let session { env["LINKC_SESSION"] = session }
        return MCPServer(
            workspaceRoot: tempDir.path,
            environment: env,
            ancestorResolver: { _ in nil },
            modelSettings: { .seeded },
            sessionResolver: { nil },
            usageReaders: [:],
            modelLists: TestModelLists.none,
            remoteControlRequests: requestStore,
            remoteControlAnswerWait: wait(world, store: requestStore))
    }

    func testToolsListIncludesTheToolWithNoRequiredArguments() throws {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]]
        let responseData = try XCTUnwrap(makeServer().handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: responseData) as? [String: Any])?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let tool = try XCTUnwrap(tools.first { ($0["name"] as? String) == "linkc_remote_control" })

        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        XCTAssertEqual((schema["properties"] as? [String: Any])?.count, 0)
        XCTAssertNil(schema["required"])
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("every Claude Code session linkC runs"), description)
        XCTAssertTrue(description.contains("only sessions in linkC's own terminals"), "it says what it cannot reach: \(description)")
        XCTAssertTrue(description.contains("<project> · <session title>"), description)
    }

    /// The tool writes where only a linkC that knows Remote Control reads.
    func testTheToolWritesToTheRemoteControlFolder() {
        let srv = MCPServer(workspaceRoot: tempDir.path, environment: ["LINKC_AGENT": "claude"], modelSettings: { .seeded })
        XCTAssertEqual(srv.remoteControlRequests.directory, OpenRequestStore.remoteControlApplicationSupport.directory)
        XCTAssertNotEqual(srv.remoteControlRequests.directory, srv.handoffRequests.directory)
        XCTAssertEqual(srv.remoteControlAnswerWait.timeout, RemoteControl.answerTimeout)
        XCTAssertEqual(RemoteControl.answerWithin, 20, "the wait of the handoff tool and the linkc command")
        XCTAssertEqual(RemoteControl.answerTimeout, 30)
        XCTAssertGreaterThanOrEqual(RemoteControl.answerTimeout - RemoteControl.answerWithin, 10,
                                    "a sweep late by seconds still answers before the tool gives up")
    }

    func testTheAnswerIsReturnedAsTheToolResult() throws {
        let world = World()
        world.answer = OpenResult(ok: true, sessionId: nil, message: "2 Claude Code sessions are open in linkC.\np · a: connected\np · b: connected")
        let res = try mcpCall(makeServer(world: world), "linkc_remote_control")

        XCTAssertFalse(res.isError, res.text)
        XCTAssertEqual(res.text, "2 Claude Code sessions are open in linkC.\np · a: connected\np · b: connected")
        XCTAssertTrue(requestStore.pending().isEmpty)
        XCTAssertNil(try requestStore.result(for: try XCTUnwrap(world.seen).id), "the collected answer is removed")
    }

    func testTheRequestNamesTheClaudeAgentAndTheCallersFolder() throws {
        let world = World()
        world.answer = OpenResult(ok: true, sessionId: nil, message: "No Claude Code session is open in linkC.")
        _ = try mcpCall(makeServer(world: world), "linkc_remote_control")

        let seen = try XCTUnwrap(world.seen)
        XCTAssertEqual(seen.agent, .claude)
        XCTAssertEqual(seen.folder, ProjectPath.canonical(tempDir.path))
        XCTAssertNil(seen.prompt)
        XCTAssertNil(seen.handoffFrom)
    }

    /// A failure in any session is an error to the caller, with every session's line in it.
    func testAFailureAnswerIsAnError() throws {
        let world = World()
        world.answer = OpenResult(ok: false, sessionId: nil, message: "1 Claude Code session is open in linkC.\np: failed: Remote Control isn't connected.")
        let res = try mcpCall(makeServer(world: world), "linkc_remote_control")

        XCTAssertTrue(res.isError)
        XCTAssertEqual(res.text, "1 Claude Code session is open in linkC.\np: failed: Remote Control isn't connected.")
    }

    /// linkC answers within `RemoteControl.answerWithin`, which a busy session can use up: the tool waits past it.
    func testAnAnswerAfterTwentySecondsStillArrives() throws {
        let world = World()
        world.answer = OpenResult(ok: true, sessionId: nil, message: "1 Claude Code session is open in linkC.\np: still in progress; linkC keeps working on it and tells you if it fails")
        world.answerAt = RemoteControl.answerWithin + 1
        let res = try mcpCall(makeServer(world: world), "linkc_remote_control")

        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(res.text.contains("still in progress"), res.text)
    }

    /// A linkC that predates Remote Control never answers, and neither does one that is not running. The
    /// request is withdrawn, so nothing is typed from it and trying again is safe.
    func testAnUnansweredRequestIsWithdrawnAndSaysTryingAgainIsSafe() throws {
        let res = try mcpCall(makeServer(), "linkc_remote_control")

        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.text.contains("did not pick up the Remote Control request within 30 seconds"), res.text)
        XCTAssertTrue(res.text.contains("withdrawn, so nothing was typed into any session and trying again is safe"), res.text)
        XCTAssertTrue(res.text.contains("not running, busy, or older than this tool"), res.text)
        XCTAssertTrue(requestStore.pending().isEmpty, "the request is withdrawn")
    }

    /// linkC took the request and never answered: it may still be typing, so trying again is not called safe.
    func testARequestLinkCTookButNeverAnsweredIsReportedAsPossiblyUnderWay() throws {
        let world = World()
        world.takes = true
        let res = try mcpCall(makeServer(world: world), "linkc_remote_control")

        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.text.contains("took the Remote Control request but did not answer within 30 seconds"), res.text)
        XCTAssertTrue(res.text.contains("may still be turning Remote Control on"), res.text)
        XCTAssertFalse(res.text.contains("trying again is safe"), res.text)
    }

    func testARequestThatCannotBeWrittenIsAnError() throws {
        // A file where the folder goes, so writing the request fails.
        try Data().write(to: requestStore.directory)
        let res = try mcpCall(makeServer(), "linkc_remote_control")

        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.text.contains("the Remote Control request could not be written"), res.text)
    }

    func testAnUnidentifiedCallerIsRefused() throws {
        let res = try mcpCall(makeServer(session: nil, agent: nil), "linkc_remote_control")

        XCTAssertTrue(res.isError)
        XCTAssertEqual(res.text, MCPServer.unidentifiedCallerMessage)
        XCTAssertTrue(requestStore.pending().isEmpty)
    }
}
