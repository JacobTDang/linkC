import XCTest
@testable import LinkCKit

/// A stand-in for `agent-browser mcp`: records what the proxy sends it and lets the test answer.
final class FakeAgentBrowserChild: AgentBrowserChild, @unchecked Sendable {
    let port: Int
    let sessionName: String
    let onLine: (Data) -> Void
    let onExit: (Int32, String) -> Void
    var sent: [[String: Any]] = []
    var stopped = false

    init(port: Int, sessionName: String, onLine: @escaping (Data) -> Void, onExit: @escaping (Int32, String) -> Void) {
        self.port = port
        self.sessionName = sessionName
        self.onLine = onLine
        self.onExit = onExit
    }

    func send(_ line: Data) {
        sent.append((try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? ["unparsed": String(decoding: line, as: UTF8.self)])
    }

    func stop() { stopped = true }

    var methods: [String] { sent.compactMap { $0["method"] as? String } }

    /// Answers the proxy's own `initialize`.
    func completeHandshake() {
        guard let request = sent.first(where: { $0["method"] as? String == "initialize" }) else {
            XCTFail("the proxy never sent initialize")
            return
        }
        reply(id: request["id"]!, result: ["protocolVersion": "2024-11-05", "capabilities": ["tools": [:]],
                                           "serverInfo": ["name": "agent-browser", "version": "0.41.2"]])
    }

    func reply(id: Any, result: [String: Any]) {
        line(["jsonrpc": "2.0", "id": id, "result": result])
    }

    func line(_ object: [String: Any]) {
        onLine(try! JSONSerialization.data(withJSONObject: object))
    }
}

final class FakeAgentBrowserSpawner: AgentBrowserSpawning, @unchecked Sendable {
    var children: [FakeAgentBrowserChild] = []
    var failure: Error?

    func spawn(port: Int, sessionName: String, onLine: @escaping @Sendable (Data) -> Void,
               onExit: @escaping @Sendable (Int32, String) -> Void) throws -> any AgentBrowserChild {
        if let failure { throw failure }
        let child = FakeAgentBrowserChild(port: port, sessionName: sessionName, onLine: onLine, onExit: onExit)
        children.append(child)
        return child
    }
}

final class BrowserMCPProxyTests: XCTestCase {
    private var spawner: FakeAgentBrowserSpawner!
    private var out: [[String: Any]] = []
    private var logs: [String] = []
    /// What the proxy asked to run later, and after how long.
    private var timers: [(delay: TimeInterval, work: () -> Void)] = []
    /// What the closer was asked to do, in order.
    private var steps: [String] = []
    /// The tab agent-browser has the session pinned to.
    private var pinnedTab: String?
    private var closeSessionError: Error?
    private var closeTargetError: Error?
    private var proxy: BrowserMCPProxy!

    override func setUp() {
        spawner = FakeAgentBrowserSpawner()
        out = []
        logs = []
        timers = []
        steps = []
        pinnedTab = "TAB-1"
        closeSessionError = nil
        closeTargetError = nil
        let closer = BrowserTabCloser(
            pinnedTarget: { [unowned self] name in steps.append("read \(name)"); return pinnedTab },
            closeSession: { [unowned self] name in
                steps.append("close \(name)")
                if let closeSessionError { throw closeSessionError }
            },
            closeTarget: { [unowned self] id, port in
                steps.append("closeTarget \(id) \(port)")
                if let closeTargetError { throw closeTargetError }
            })
        proxy = BrowserMCPProxy(
            sessionName: "linkc-S1", spawner: spawner, closer: closer,
            log: { [unowned self] in logs.append($0) },
            after: { [unowned self] delay, work in timers.append((delay, work)) }
        ) { [unowned self] line in
            self.out.append(try! XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any]))
        }
    }

    private func agent(_ object: [String: Any]) {
        proxy.receive(try! JSONSerialization.data(withJSONObject: object))
    }

    private func initialize() {
        agent(["jsonrpc": "2.0", "id": 1, "method": "initialize",
               "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "claude-code"]]])
        agent(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    private func reply(to id: Int) -> [String: Any]? {
        out.first { ($0["id"] as? Int) == id }
    }

    private var listChangedCount: Int {
        out.filter { $0["method"] as? String == "notifications/tools/list_changed" }.count
    }

    private func toolCall(_ id: Int) {
        agent(["jsonrpc": "2.0", "id": id, "method": "tools/call",
               "params": ["name": "agent_browser_open", "arguments": ["url": "https://example.com"]]])
    }

    private func errorText(_ id: Int) -> String? {
        guard let result = reply(to: id)?["result"] as? [String: Any], result["isError"] as? Bool == true else { return nil }
        return ((result["content"] as? [[String: Any]])?.first?["text"]) as? String
    }

    // MARK: - No browser file

    func testWithNoBrowserFileItDeclaresListChangedListsNoToolsAndSaysHowToAddOne() {
        proxy.browserFile(.success(nil))
        initialize()

        let initialized = reply(to: 1)?["result"] as? [String: Any]
        XCTAssertEqual((initialized?["capabilities"] as? [String: Any])?["tools"] as? [String: Bool], ["listChanged": true])
        XCTAssertEqual((initialized?["serverInfo"] as? [String: Any])?["name"] as? String, "linkc-browser")
        XCTAssertEqual(initialized?["protocolVersion"] as? String, "2025-06-18")

        agent(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        XCTAssertEqual(((reply(to: 2)?["result"] as? [String: Any])?["tools"] as? [Any])?.count, 0)

        toolCall(3)
        XCTAssertEqual(errorText(3), "No browser in this project. Add one from + → Browser in linkC.")
        XCTAssertTrue(spawner.children.isEmpty)
        XCTAssertEqual(listChangedCount, 0)
    }

    func testAPingIsAnswered() {
        proxy.browserFile(.success(nil))
        agent(["jsonrpc": "2.0", "id": 9, "method": "ping"])
        XCTAssertNotNil(reply(to: 9)?["result"])
    }

    // MARK: - The file appears

    func testWhenTheFileAppearsAgentBrowserStartsOnItsPortAndTheAgentIsToldOnce() throws {
        proxy.browserFile(.success(nil))
        initialize()

        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        let child = try XCTUnwrap(spawner.children.first)
        XCTAssertEqual(child.port, 43117)
        XCTAssertEqual(child.sessionName, "linkc-S1")
        XCTAssertEqual(child.methods, ["initialize"])
        XCTAssertEqual(listChangedCount, 0, "not until agent-browser is ready")

        child.completeHandshake()
        XCTAssertEqual(child.methods, ["initialize", "notifications/initialized"])
        XCTAssertEqual(listChangedCount, 1)

        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        XCTAssertEqual(spawner.children.count, 1, "the same file again changes nothing")
        XCTAssertEqual(listChangedCount, 1)
    }

    /// Requests are forwarded unchanged, and agent-browser's replies come back unchanged.
    func testToolRequestsAndRepliesPassThroughUnchanged() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()

        agent(["jsonrpc": "2.0", "id": 5, "method": "tools/list", "params": ["cursor": "x"]])
        let forwarded = try XCTUnwrap(child.sent.last)
        XCTAssertEqual(forwarded["id"] as? Int, 5)
        XCTAssertEqual(forwarded["params"] as? [String: String], ["cursor": "x"])
        child.reply(id: 5, result: ["tools": [["name": "agent_browser_open"]]])

        XCTAssertEqual(((reply(to: 5)?["result"] as? [String: Any])?["tools"] as? [[String: String]])?.first?["name"], "agent_browser_open")
    }

    /// A browser that is already there when the server starts is no change: the agent asks for the
    /// tools itself, and the request waits for agent-browser's handshake.
    func testAFileThereAtStartSendsNoListChangedAndTheFirstListWaitsForTheHandshake() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        agent(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let child = try XCTUnwrap(spawner.children.first)
        XCTAssertNil(reply(to: 2))
        XCTAssertFalse(child.sent.contains { $0["id"] as? Int == 2 }, "held until the handshake")

        child.completeHandshake()

        XCTAssertTrue(child.sent.contains { $0["id"] as? Int == 2 })
        XCTAssertEqual(listChangedCount, 0)
    }

    // MARK: - The file goes, or its port changes

    func testWhenTheFileGoesAgentBrowserStopsTheAgentIsToldAndACallInFlightFails() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()
        toolCall(7)

        proxy.browserFile(.success(nil))

        XCTAssertTrue(child.stopped)
        XCTAssertEqual(steps, ["close linkc-S1"], "the session's daemon goes with the browser, not at its idle timeout")
        XCTAssertEqual(listChangedCount, 1)
        XCTAssertTrue(errorText(7)?.contains("browser was closed") == true, errorText(7) ?? "no error")
        agent(["jsonrpc": "2.0", "id": 8, "method": "tools/list"])
        XCTAssertEqual(((reply(to: 8)?["result"] as? [String: Any])?["tools"] as? [Any])?.count, 0)
        child.onExit(15, "")
        toolCall(9)
        XCTAssertEqual(errorText(9), "No browser in this project. Add one from + → Browser in linkC.",
                       "its exit after the stop is not taken for a crash")
    }

    func testAPortChangeStartsAgentBrowserOnTheNewPortAndTellsTheAgentOnce() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let first = try XCTUnwrap(spawner.children.first)
        first.completeHandshake()

        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 50001)))

        XCTAssertTrue(first.stopped)
        let second = try XCTUnwrap(spawner.children.last)
        XCTAssertEqual(second.port, 50001)
        XCTAssertEqual(listChangedCount, 0)
        second.completeHandshake()
        XCTAssertEqual(listChangedCount, 1)
    }

    /// A late line from a stopped agent-browser is not taken for the new one's.
    func testLinesFromAStoppedAgentBrowserAreIgnored() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let first = try XCTUnwrap(spawner.children.first)
        first.completeHandshake()
        proxy.browserFile(.success(nil))
        let before = out.count

        first.line(["jsonrpc": "2.0", "method": "notifications/message", "params": ["data": "late"]])

        XCTAssertEqual(out.count, before)
    }

    // MARK: - agent-browser exits by itself

    func testAnAgentBrowserThatExitsSaysWhyOnTheNextCallAndStartsAgainOnTheOneAfter() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()

        child.onExit(101, "thread 'main' panicked\nat src/daemon.rs:12")
        XCTAssertEqual(listChangedCount, 0)
        toolCall(4)
        let error = try XCTUnwrap(errorText(4))
        XCTAssertTrue(error.contains("exited with status 101"), error)
        XCTAssertTrue(error.contains("at src/daemon.rs:12"), error)
        XCTAssertEqual(spawner.children.count, 1, "not started again silently")

        toolCall(5)
        let again = try XCTUnwrap(spawner.children.last)
        XCTAssertEqual(spawner.children.count, 2)
        again.completeHandshake()
        XCTAssertTrue(again.sent.contains { $0["id"] as? Int == 5 }, "the call goes to the new one")
    }

    func testAnAgentBrowserThatCannotStartSaysWhy() {
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()

        toolCall(3)

        XCTAssertTrue(errorText(3)?.contains("agent-browser was not found in /usr/bin") == true, errorText(3) ?? "no error")
    }

    func testABrowserFileThatCannotBeReadIsNamedInTheError() {
        proxy.browserFile(.failure(LinkCError.process("linkC's browser file /x.json is not a browser file")))
        initialize()

        toolCall(3)

        XCTAssertTrue(errorText(3)?.contains("/x.json is not a browser file") == true, errorText(3) ?? "no error")
    }

    // MARK: - The agent closes the server

    func testEndingClosesTheServersOwnTabThroughAgentBrowserThenDevTools() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()

        let problems = proxy.end()

        XCTAssertTrue(child.stopped)
        XCTAssertEqual(steps, ["read linkc-S1", "close linkc-S1", "closeTarget TAB-1 43117"])
        XCTAssertEqual(problems, [])
    }

    func testEndingWithNoBrowserClosesNothing() {
        proxy.browserFile(.success(nil))

        let problems = proxy.end()

        XCTAssertEqual(steps, [])
        XCTAssertEqual(problems, [])
    }

    func testEndingSaysWhatCouldNotBeClosed() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        closeSessionError = LinkCError.process("daemon refused")
        closeTargetError = LinkCError.process("Chrome is gone")

        let problems = proxy.end()

        XCTAssertEqual(problems.count, 2)
        XCTAssertTrue(problems[0].contains("daemon refused"), problems[0])
        XCTAssertTrue(problems[1].contains("Chrome is gone"), problems[1])
    }

    /// A session that never opened a tab of its own still has a daemon: it is closed, and no tab is.
    func testEndingWithNoPinnedTabStillClosesTheSession() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        try XCTUnwrap(spawner.children.first).completeHandshake()
        pinnedTab = nil

        let problems = proxy.end()

        XCTAssertEqual(steps, ["read linkc-S1", "close linkc-S1"])
        XCTAssertEqual(problems, [])
    }

    func testASessionThatCannotBeClosedWhenTheFileGoesIsLogged() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        closeSessionError = LinkCError.process("daemon refused")

        proxy.browserFile(.success(nil))

        XCTAssertTrue(logs.contains { $0.contains("daemon refused") }, "\(logs)")
    }

    /// agent-browser is not installed: no session was ever made, and `agent-browser close` could only
    /// fail, so the agent's closing the server closes no session and reports no problem.
    func testEndingWhenAgentBrowserNeverStartedClosesNoSession() {
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        closeSessionError = LinkCError.process("agent-browser was not found in /usr/bin")

        let problems = proxy.end()

        XCTAssertFalse(steps.contains("close linkc-S1"), "\(steps)")
        XCTAssertEqual(problems, [])
    }

    func testTheBrowserFileGoingWhenAgentBrowserNeverStartedClosesNoSessionAndLogsNothing() {
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        closeSessionError = LinkCError.process("agent-browser was not found in /usr/bin")
        logs = []

        proxy.browserFile(.success(nil))

        XCTAssertFalse(steps.contains("close linkc-S1"), "\(steps)")
        XCTAssertEqual(logs, [])
    }

    /// agent-browser ran once and exited by itself: its session's daemon may still be there, so the end
    /// closes it.
    func testEndingAfterAgentBrowserExitedStillClosesItsSession() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()
        child.onExit(1, "")

        let problems = proxy.end()

        XCTAssertTrue(steps.contains("close linkc-S1"), "\(steps)")
        XCTAssertEqual(problems, [])
    }

    /// A session once closed is not closed again for a browser agent-browser never started for.
    func testASessionClosedWhenTheFileWentIsNotClosedAgainForABrowserItNeverStartedFor() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        proxy.browserFile(.success(nil))
        XCTAssertEqual(steps.filter { $0 == "close linkc-S1" }.count, 1)
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43118)))

        let problems = proxy.end()

        XCTAssertEqual(steps.filter { $0 == "close linkc-S1" }.count, 1, "\(steps)")
        XCTAssertEqual(problems, [])
    }

    // MARK: - agent-browser does not get ready

    /// The agent listed no tools before the browser came; agent-browser then could not start. The agent
    /// is told the tools changed, so its next request names why.
    func testAnAgentBrowserThatCannotStartWhenTheFileAppearsIsAnnouncedAndLogged() throws {
        proxy.browserFile(.success(nil))
        initialize()
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")

        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))

        XCTAssertEqual(listChangedCount, 1)
        XCTAssertTrue(logs.contains { $0.contains("agent-browser was not found in /usr/bin") }, "\(logs)")
        agent(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let error = try XCTUnwrap((reply(to: 2)?["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(error.contains("agent-browser was not found in /usr/bin"), error)
    }

    func testAnAgentBrowserThatExitsBeforeItsHandshakeIsAnnouncedAndLogged() throws {
        proxy.browserFile(.success(nil))
        initialize()
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        let child = try XCTUnwrap(spawner.children.first)

        child.onExit(2, "error: unknown flag --tools")

        XCTAssertEqual(listChangedCount, 1)
        XCTAssertTrue(logs.contains { $0.contains("exited with status 2") }, "\(logs)")
        agent(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let error = try XCTUnwrap((reply(to: 2)?["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(error.contains("unknown flag --tools"), error)
    }

    /// A start an agent's own request asked for is answered through that request, not announced: an
    /// agent that lists again on every announcement would otherwise start it in a loop.
    func testACrashTheAgentWasToldThroughItsRequestIsNotAnnounced() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let first = try XCTUnwrap(spawner.children.first)
        first.completeHandshake()
        first.onExit(1, "")
        toolCall(3)
        spawner.failure = LinkCError.process("agent-browser was not found in /usr/bin")

        toolCall(4)

        XCTAssertTrue(errorText(4)?.contains("agent-browser was not found") == true, errorText(4) ?? "no error")
        XCTAssertEqual(listChangedCount, 0)
    }

    /// agent-browser that never answers the handshake is stopped after 20 s, and what waited is told why.
    func testAnAgentBrowserThatNeverAnswersTheHandshakeIsStoppedAndTheWaitingRequestsFail() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        agent(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let child = try XCTUnwrap(spawner.children.first)
        let timer = try XCTUnwrap(timers.last)
        XCTAssertEqual(timer.delay, 20)

        timer.work()

        XCTAssertTrue(child.stopped)
        let error = try XCTUnwrap((reply(to: 2)?["error"] as? [String: Any])?["message"] as? String)
        XCTAssertTrue(error.contains("did not answer"), error)
        XCTAssertTrue(logs.contains { $0.contains("did not answer") }, "\(logs)")
        child.onExit(15, "")
        toolCall(3)
        XCTAssertEqual(spawner.children.count, 2, "the next request starts it again")
    }

    func testTheHandshakeTimeoutDoesNothingOnceAgentBrowserIsReady() throws {
        proxy.browserFile(.success(BrowserFile(root: "/repo", port: 43117)))
        initialize()
        let child = try XCTUnwrap(spawner.children.first)
        child.completeHandshake()

        try XCTUnwrap(timers.last).work()

        XCTAssertFalse(child.stopped)
        toolCall(3)
        XCTAssertTrue(child.sent.contains { $0["id"] as? Int == 3 })
    }

    // MARK: - Names and commands

    func testTheSessionNameIsTheLinkCSessionsOrElseThePids() {
        XCTAssertEqual(BrowserMCPProxy.sessionName(environment: ["LINKC_SESSION": "S-9"], pid: 42), "linkc-S-9")
        XCTAssertEqual(BrowserMCPProxy.sessionName(environment: ["LINKC_SESSION": ""], pid: 42), "linkc-42")
        XCTAssertEqual(BrowserMCPProxy.sessionName(environment: [:], pid: 42), "linkc-42")
    }

    func testAgentBrowserRunsWithTheCoreToolsPinnedToItsSessionOnTheBrowsersPort() {
        let command = LiveAgentBrowserSpawner.command(executable: "/bin/agent-browser", port: 43117, sessionName: "linkc-S1")
        XCTAssertEqual(command.arguments, ["mcp", "--tools", "core"])
        XCTAssertEqual(command.environment, ["AGENT_BROWSER_CDP": "43117", "AGENT_BROWSER_PIN_TAB": "1",
                                             "AGENT_BROWSER_SESSION": "linkc-S1"])
    }
}
