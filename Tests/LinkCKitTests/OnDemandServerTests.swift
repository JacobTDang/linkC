import XCTest
@testable import LinkCKit

/// A stand-in for a tool server: records what the proxy sends it and lets the test answer.
private final class FakeToolServer: OnDemandChild, @unchecked Sendable {
    let onLine: (Data) -> Void
    let onExit: (Int32) -> Void
    var sent: [[String: Any]] = []
    var stopped = false

    init(onLine: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) {
        self.onLine = onLine
        self.onExit = onExit
    }

    func send(_ line: Data) throws {
        sent.append(try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any]))
    }

    func stop() { stopped = true }

    var methods: [String] { sent.compactMap { $0["method"] as? String } }

    /// Answers the last request for `method` the proxy sent.
    func answer(_ method: String, _ result: [String: Any]) throws {
        let request = try XCTUnwrap(sent.last { $0["method"] as? String == method }, "never asked for \(method)")
        try line(["jsonrpc": "2.0", "id": try XCTUnwrap(request["id"]), "result": result])
    }

    func line(_ object: [String: Any]) throws {
        onLine(try JSONSerialization.data(withJSONObject: object))
    }
}

/// The proxy that stands in for a tool server until a tool is called.
final class OnDemandServerTests: XCTestCase {
    private var servers: [FakeToolServer] = []
    private var out: [[String: Any]] = []
    private var saved: [ServerCard?] = []
    private var finished: [Int32] = []
    private var logs: [String] = []
    private var timers: [(delay: TimeInterval, work: () -> Void)] = []
    private var startFailure: Error?

    private let hello: [String: Any] = [
        "protocolVersion": "2025-06-18", "capabilities": ["tools": [String: Any]()],
        "serverInfo": ["name": "sums", "version": "1"], "instructions": "Adds numbers.",
    ]
    private let oneTool: [String: Any] = ["tools": [["name": "add", "inputSchema": ["type": "object"]]]]
    private let twoTools: [String: Any] = ["tools": [["name": "add"], ["name": "subtract"]]]

    private func makeProxy(card: ServerCard? = nil) -> OnDemandServer {
        OnDemandServer(
            card: card,
            start: { onLine, onExit in
                if let startFailure = self.startFailure { throw startFailure }
                let server = FakeToolServer(onLine: onLine, onExit: onExit)
                self.servers.append(server)
                return server
            },
            save: { self.saved.append($0) },
            finish: { self.finished.append($0) },
            send: { self.out.append((try? JSONSerialization.jsonObject(with: $0) as? [String: Any]) ?? [:]) },
            log: { self.logs.append($0) },
            after: { self.timers.append(($0, $1)) })
    }

    private func card(tools: [String: Any]? = nil) -> ServerCard {
        ServerCard(requestedVersion: "2025-06-18", hello: hello, lists: ["tools/list": tools ?? oneTool])
    }

    private func ask(_ proxy: OnDemandServer, _ method: String, id: Int? = nil, _ params: [String: Any] = [:]) throws {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { message["id"] = id }
        proxy.receive(try JSONSerialization.data(withJSONObject: message))
    }

    private func greet(_ proxy: OnDemandServer, version: String = "2025-06-18") throws {
        try ask(proxy, "initialize", id: 0, ["protocolVersion": version, "capabilities": ["roots": [String: Any]()]])
        try ask(proxy, "notifications/initialized")
    }

    private func answer(to id: Int) throws -> [String: Any] {
        try XCTUnwrap(out.first { $0["id"] as? Int == id }, "no answer to \(id)")
    }

    private func result(of id: Int) throws -> NSDictionary {
        try XCTUnwrap(answer(to: id)["result"] as? NSDictionary)
    }

    // MARK: - With a card

    func testACardAnswersTheGreetingAndTheListsWithoutStartingTheServer() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/list", id: 1)
        try ask(proxy, "ping", id: 2)

        XCTAssertTrue(servers.isEmpty)
        XCTAssertEqual(try result(of: 0)["instructions"] as? String, "Adds numbers.")
        XCTAssertEqual(try result(of: 1), oneTool as NSDictionary)
        XCTAssertEqual(try result(of: 2), [:])
        let capabilities = try result(of: 0)["capabilities"] as? [String: [String: Bool]]
        XCTAssertEqual(capabilities, ["tools": ["listChanged": true]], "the proxy may have to say the tools changed")
    }

    // MARK: - Closed from Settings

    func testAClosedServerStartsAgainAtTheNextCall() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5, ["name": "add"])
        try servers[0].answer("initialize", hello)
        try ask(proxy, "tools/call", id: 6, ["name": "add"])

        proxy.close()
        XCTAssertTrue(servers[0].stopped)
        XCTAssertTrue(finished.isEmpty, "the session keeps its connection")
        for id in [5, 6] {
            let error = try XCTUnwrap(answer(to: id)["error"] as? [String: Any])
            XCTAssertEqual(error["message"] as? String, "the server was closed from linkC; its next call starts it again")
        }
        servers[0].onExit(0)
        XCTAssertTrue(finished.isEmpty)

        try ask(proxy, "tools/list", id: 7)
        XCTAssertEqual(servers.count, 1, "the card answers again")
        try ask(proxy, "tools/call", id: 8, ["name": "add"])
        XCTAssertEqual(servers.count, 2)
        try servers[1].answer("initialize", hello)
        try servers[1].answer("tools/call", ["content": []])
        XCTAssertNotNil(try result(of: 8)["content"])
    }

    func testAServerClosedWhileItStartsAnswersTheCallThatWaited() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5, ["name": "add"])
        proxy.close()
        XCTAssertNotNil(try answer(to: 5)["error"])
        timers.forEach { $0.work() }
        XCTAssertTrue(finished.isEmpty, "the wait for its greeting is over too")
    }

    func testClosingAServerThatDoesNotRunChangesNothing() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        let said = out.count
        proxy.close()
        XCTAssertEqual(out.count, said)
        XCTAssertTrue(finished.isEmpty)
    }

    /// Claude asks this before it greets a server, and greets the ones that do not know it.
    func testTheNewerProtocolIsDeclinedWithoutStartingTheServer() throws {
        for proxy in [makeProxy(card: card()), makeProxy()] {
            out = []
            try ask(proxy, "server/discover", id: 9)
            XCTAssertEqual((try answer(to: 9)["error"] as? [String: Any])?["code"] as? Int, -32601)
            XCTAssertTrue(servers.isEmpty)
        }
    }

    func testTheFirstCallStartsTheServerWithTheAgentsOwnGreetingAndThenReachesIt() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5, ["name": "add"])

        let server = try XCTUnwrap(servers.first)
        XCTAssertEqual(server.methods, ["initialize"], "the call waits for the greeting")
        let params = try XCTUnwrap(server.sent[0]["params"] as? [String: Any])
        XCTAssertNotNil((params["capabilities"] as? [String: Any])?["roots"], "the agent's capabilities are passed on")

        try server.answer("initialize", hello)
        XCTAssertEqual(server.methods, ["initialize", "notifications/initialized", "tools/call", "tools/list"])
        try server.answer("tools/call", ["content": [["type": "text", "text": "3"]]])
        XCTAssertNotNil(try result(of: 5)["content"])
        XCTAssertEqual(out.filter { $0["id"] as? Int == 0 }.count, 1, "the greeting is answered once")
    }

    func testAServerThatWasCalledIsNeverPutAwayAndTheNextCallGoesStraightToIt() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try server.answer("tools/list", oneTool)
        for timer in timers { timer.work() }
        XCTAssertFalse(server.stopped)
        try ask(proxy, "tools/call", id: 6)
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(server.sent.last?["id"] as? Int, 6)
    }

    func testAChangedToolListIsSavedAndTheAgentIsTold() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try server.answer("tools/list", twoTools)

        XCTAssertEqual(saved.last??.lists["tools/list"].map { $0 as NSDictionary }, twoTools as NSDictionary)
        XCTAssertEqual(out.last?["method"] as? String, "notifications/tools/list_changed")
        XCTAssertFalse(out.contains { $0["id"] is String }, "the proxy's own requests stay its own")
    }

    func testAnUnchangedToolListIsNotAnnounced() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        try XCTUnwrap(servers.first).answer("initialize", hello)
        try XCTUnwrap(servers.first).answer("tools/list", oneTool)
        XCTAssertFalse(out.contains { $0["method"] != nil })
    }

    func testACardMadeForAnotherProtocolVersionIsNotUsed() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy, version: "2026-01-01")
        XCTAssertEqual(servers.first?.methods, ["initialize", "notifications/initialized"])
        XCTAssertTrue(out.isEmpty, "only the server itself can answer")
    }

    func testAListTheCardDoesNotHaveIsAskedOfTheServer() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "prompts/list", id: 3)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try server.answer("prompts/list", ["prompts": [Any]()])
        XCTAssertEqual(try result(of: 3), ["prompts": [Any]()])
        XCTAssertEqual(saved.last??.lists.keys.sorted(), ["prompts/list", "tools/list"])
    }

    // MARK: - Without a card

    func testWithNoCardTheServerAnswersAndIsPutAwayOnceNothingWasCalled() throws {
        let proxy = makeProxy()
        try greet(proxy)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try ask(proxy, "tools/list", id: 1)
        try server.answer("tools/list", oneTool)

        XCTAssertEqual(try result(of: 0), hello as NSDictionary)
        XCTAssertEqual(try result(of: 1), oneTool as NSDictionary)
        XCTAssertEqual(saved.last??.requestedVersion, "2025-06-18")
        let quiet = try XCTUnwrap(timers.last { $0.delay == OnDemandServer.quietPeriod })
        quiet.work()
        XCTAssertTrue(server.stopped)

        server.onExit(0)
        XCTAssertTrue(finished.isEmpty, "a server put away is not one that failed")
        try ask(proxy, "tools/list", id: 2)
        XCTAssertEqual(try result(of: 2), oneTool as NSDictionary)
        XCTAssertEqual(servers.count, 1)
        try ask(proxy, "tools/call", id: 3)
        XCTAssertEqual(servers.count, 2, "a call starts it again")
    }

    func testARequestStillUnansweredKeepsTheServer() throws {
        let proxy = makeProxy()
        try greet(proxy)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try ask(proxy, "tools/list", id: 1)
        try server.answer("tools/list", oneTool)
        try ask(proxy, "resources/list", id: 2)
        for timer in timers where timer.delay == OnDemandServer.quietPeriod { timer.work() }
        XCTAssertFalse(server.stopped)
        try server.answer("resources/list", ["resources": [Any]()])
        try XCTUnwrap(timers.last).work()
        XCTAssertTrue(server.stopped)
    }

    /// Its tools come and go while it runs, so nothing saved can stand in for it.
    func testAServerWhoseToolsChangeByThemselvesIsKeptRunningAndNotSaved() throws {
        let proxy = makeProxy()
        try greet(proxy)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try server.line(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        try ask(proxy, "tools/list", id: 1)
        try server.answer("tools/list", oneTool)
        for timer in timers where timer.delay == OnDemandServer.quietPeriod { timer.work() }
        XCTAssertFalse(server.stopped)
        XCTAssertEqual(saved, [nil], "a card another session kept is forgotten")
        XCTAssertEqual(out.filter { $0["method"] as? String == "notifications/tools/list_changed" }.count, 1)
    }

    func testAListInPagesIsNotSavedAndTheServerStays() throws {
        let proxy = makeProxy()
        try greet(proxy)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try ask(proxy, "tools/list", id: 1)
        try server.answer("tools/list", oneTool.merging(["nextCursor": "2"]) { $1 })
        for timer in timers where timer.delay == OnDemandServer.quietPeriod { timer.work() }
        XCTAssertFalse(server.stopped)
        XCTAssertEqual(saved, [nil])
    }

    func testTheServersOwnRequestsAndTheAgentsAnswersPassThrough() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        let server = try XCTUnwrap(servers.first)
        try server.answer("initialize", hello)
        try server.line(["jsonrpc": "2.0", "id": 0, "method": "roots/list"])
        XCTAssertEqual(out.last?["method"] as? String, "roots/list")
        proxy.receive(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 0, "result": ["roots": [Any]()]]))
        XCTAssertNotNil(server.sent.last?["result"])
    }

    // MARK: - Failures

    func testAServerThatEndsByItselfEndsTheProxyWithItsStatus() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        try XCTUnwrap(servers.first).onExit(3)
        XCTAssertEqual(finished, [3])
        XCTAssertNotNil(try answer(to: 5)["error"], "the call that waited is told")
    }

    func testAServerThatCannotStartFailsTheCallAndEndsTheProxy() throws {
        startFailure = LinkCError.process("no such file")
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        let error = try XCTUnwrap(answer(to: 5)["error"] as? [String: Any])
        XCTAssertTrue((error["message"] as? String)?.contains("no such file") == true, "\(error)")
        XCTAssertEqual(finished, [1])
    }

    func testAServerThatNeverAnswersTheGreetingIsStopped() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        try XCTUnwrap(timers.first { $0.delay == OnDemandServer.greetingTimeout }).work()
        XCTAssertEqual(servers.first?.stopped, true)
        XCTAssertNotNil(try answer(to: 5)["error"])
        XCTAssertEqual(finished, [1])
    }

    func testAnAnsweredGreetingIsNotTimedOut() throws {
        let proxy = makeProxy(card: card())
        try greet(proxy)
        try ask(proxy, "tools/call", id: 5)
        try XCTUnwrap(servers.first).answer("initialize", hello)
        for timer in timers where timer.delay == OnDemandServer.greetingTimeout { timer.work() }
        XCTAssertTrue(finished.isEmpty)
    }

    func testEndingStopsTheServer() throws {
        let proxy = makeProxy()
        try greet(proxy)
        proxy.end()
        XCTAssertEqual(servers.first?.stopped, true)
        XCTAssertTrue(finished.isEmpty)
    }
}

/// The saved answers, and which of the user's servers a launch wraps.
final class OnDemandConfigTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-on-demand-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func write(_ object: [String: Any], to name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    private func wrapped(_ config: [String: Any], cwd: String? = nil, without off: Set<String> = []) throws -> [String: [String: Any]] {
        let file = try write(config, to: "claude.json")
        guard let text = try OnDemandConfig.launchConfig(configFile: file, cwd: cwd ?? folder.path, binary: "/bin/linkc-mcp",
                                                         without: off)
        else { return [:] }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try XCTUnwrap(object["mcpServers"] as? [String: [String: Any]])
    }

    func testAStdioServerIsWrappedByNameAndItsSecretsStayInTheUsersFile() throws {
        let servers = try wrapped(["mcpServers": [
            "sums": ["command": "sums", "args": ["-v"], "env": ["SUMS_KEY": "hunter2"], "timeout": 5000],
            "web": ["type": "http", "url": "https://example.com/mcp"],
        ]])
        XCTAssertEqual(Array(servers.keys), ["sums"])
        let sums = try XCTUnwrap(servers["sums"])
        XCTAssertEqual(sums["command"] as? String, "/bin/linkc-mcp")
        XCTAssertEqual(sums["args"] as? [String],
                       ["--on-demand", "sums", "--config", folder.appendingPathComponent("claude.json").path])
        XCTAssertEqual(sums["timeout"] as? Int, 5000)
        XCTAssertNil(sums["env"])
    }

    func testLinkCsOwnServersAreLeftAlone() throws {
        XCTAssertTrue(try wrapped(["mcpServers": [
            MCPRegistrar.serverName: ["command": "/x/linkc-mcp"],
            MCPRegistrar.browserServerName: ["command": "/x/linkc-mcp", "args": ["--browser"]],
        ]]).isEmpty)
    }

    /// Claude warns about an entry given at launch for a server its settings deny.
    func testAServerThatIsSwitchedOffGetsNoStandIn() throws {
        let servers = try wrapped(["mcpServers": ["sums": ["command": "sums"], "maps": ["command": "maps"]]], without: ["sums"])
        XCTAssertEqual(Array(servers.keys), ["maps"])
    }

    /// Claude fills in `${NAME}` itself, and may know settings linkC does not.
    func testAServerLinkCCannotStartExactlyAsClaudeWouldIsLeftAlone() throws {
        XCTAssertTrue(try wrapped(["mcpServers": [
            "a": ["command": "${HOME}/a"],
            "b": ["command": "b", "args": ["${B:-1}"]],
            "c": ["command": "c", "env": ["C": "${C}"]],
            "d": ["command": "d", "somethingNew": true],
        ]]).isEmpty)
    }

    /// The launch's entry would win over a project's own server of the same name.
    func testANameTheProjectDefinesItselfIsLeftToTheProject() throws {
        let work = folder.appendingPathComponent("repo/sub")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        _ = try write(["mcpServers": ["shared": ["command": "theirs"]]], to: "repo/.mcp.json")
        let servers = try wrapped([
            "mcpServers": ["shared": ["command": "mine"], "local": ["command": "mine"], "free": ["command": "mine"]],
            "projects": [folder.appendingPathComponent("repo").path: ["mcpServers": ["local": ["command": "other"]]],
                         "/elsewhere": ["mcpServers": ["free": ["command": "other"]]]],
        ], cwd: work.path)
        XCTAssertEqual(Array(servers.keys), ["free"])
    }

    func testAnUnreadableConfigIsAnError() throws {
        let file = folder.appendingPathComponent("claude.json")
        try Data("{".utf8).write(to: file)
        XCTAssertThrowsError(try OnDemandConfig.launchConfig(configFile: file, cwd: folder.path, binary: "b", without: []))
    }

    func testTheServerIsReadBackWithItsEnvironment() throws {
        let file = try write(["mcpServers": ["sums": ["command": "sums", "args": ["-v"], "env": ["K": "v"]]]], to: "claude.json")
        XCTAssertEqual(try OnDemandConfig.server(named: "sums", configFile: file),
                       OnDemandConfig.Server(command: "sums", args: ["-v"], env: ["K": "v"]))
        XCTAssertThrowsError(try OnDemandConfig.server(named: "gone", configFile: file))
    }

    // MARK: - Cards

    private let server = OnDemandConfig.Server(command: "sums", args: ["-v"], env: ["K": "hunter2"])
    private let card = ServerCard(requestedVersion: "1", hello: ["instructions": "hi"], lists: ["tools/list": ["tools": [Any]()]])

    func testACardIsReadBackForTheSameServerAndFolderOnly() throws {
        let cards = ServerCards(directory: folder.appendingPathComponent("cards"))
        XCTAssertNil(try cards.read(server: server, cwd: "/a", now: Date()))
        try cards.write(card, server: server, cwd: "/a", now: Date())
        XCTAssertEqual(try cards.read(server: server, cwd: "/a", now: Date()), card)
        try cards.remove(server: server, cwd: "/b")
        XCTAssertNil(try cards.read(server: server, cwd: "/b", now: Date()), "instructions can name the folder")
        var other = server
        other.args = []
        XCTAssertNil(try cards.read(server: other, cwd: "/a", now: Date()))
        let files = try FileManager.default.contentsOfDirectory(at: cards.directory, includingPropertiesForKeys: nil)
        XCTAssertFalse(try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8).contains("hunter2"))
        try cards.remove(server: server, cwd: "/a")
        XCTAssertNil(try cards.read(server: server, cwd: "/a", now: Date()))
    }

    func testACardOlderThanADayIsNotUsedAndTheNextWriteRemovesIt() throws {
        let cards = ServerCards(directory: folder.appendingPathComponent("cards"))
        let then = Date().addingTimeInterval(-ServerCards.maxAge - 60)
        try cards.write(card, server: server, cwd: "/old", now: then)
        XCTAssertNil(try cards.read(server: server, cwd: "/old", now: Date()))
        try cards.write(card, server: server, cwd: "/new", now: Date())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cards.directory.path).count, 1)
    }

    func testACardThatCannotBeDecodedIsAnError() throws {
        let cards = ServerCards(directory: folder.appendingPathComponent("cards"))
        try cards.write(card, server: server, cwd: "/a", now: Date())
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cards.directory, includingPropertiesForKeys: nil).first)
        try Data("nonsense".utf8).write(to: file)
        XCTAssertThrowsError(try cards.read(server: server, cwd: "/a", now: Date()))
    }
}
