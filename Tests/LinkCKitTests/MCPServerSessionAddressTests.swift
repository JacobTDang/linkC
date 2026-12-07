import XCTest
@testable import LinkCKit

/// A session addressed by its id: `linkc_list_projects` shows the ids, `linkc_send_message(session:)` sends to one.
/// A terminal the user started an agent in is reached only this way.
final class MCPServerSessionAddressTests: XCTestCase {
    private var tempDir: URL!
    private var home: URL!
    private var away: URL!
    private var file: KnownProjectsFile!
    private var homeInbox: InboxStore!
    private var awayInbox: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-session-address-\(UUID().uuidString)")
        home = tempDir.appendingPathComponent("money-printer")
        away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        homeInbox = InboxStore(workspaceRoot: home.path)
        awayInbox = InboxStore(workspaceRoot: away.path)
        try writeProjects()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private let homeClaude = KnownProject.OpenSession(id: "home-claude", agent: "claude", activity: .busy, title: "Claude", state: "working")
    private let homeTerminal = KnownProject.OpenSession(
        id: "home-terminal", agent: "opencode", activity: .idle, title: "OpenCode", state: "ready", adopted: true)
    private let awayTerminal = KnownProject.OpenSession(
        id: "away-terminal", agent: "codex", activity: .idle, title: "Codex", state: "ready", adopted: true)
    private let awayLaunched = KnownProject.OpenSession(
        id: "away-launched", agent: "codex", activity: .busy, title: "Task 1a2b: fix", state: "working")

    private func writeProjects(home homeSessions: [KnownProject.OpenSession]? = nil,
                               away awaySessions: [KnownProject.OpenSession]? = nil) throws {
        try file.write([
            KnownProject(path: ProjectPath.canonical(home.path), sessions: homeSessions ?? [homeClaude, homeTerminal]),
            KnownProject(path: ProjectPath.canonical(away.path), sessions: awaySessions ?? [awayTerminal, awayLaunched])
        ])
    }

    private func homeServer(session: String? = "home-claude") -> MCPServer {
        var env = ["LINKC_AGENT": "claude"]
        if let session { env["LINKC_SESSION"] = session }
        return MCPServer(workspaceRoot: home.path, inboxStore: homeInbox, environment: env,
                         ancestorResolver: { _ in nil }, modelSettings: { .seeded },
                         sessionResolver: { nil }, usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none, knownProjects: file)
    }

    private func call(_ server: MCPServer, _ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    private func send(_ arguments: [String: Any], as server: MCPServer? = nil) throws -> (text: String, isError: Bool) {
        try call(server ?? homeServer(), "linkc_send_message", ["message": "ping"].merging(arguments) { _, new in new })
    }

    private func assertNothingQueued(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try awayInbox.fetchPending().isEmpty, "away: \(message)", file: file, line: line)
        XCTAssertTrue(try homeInbox.fetchPending().isEmpty, "home: \(message)", file: file, line: line)
    }

    // MARK: - linkc_list_projects

    func testTheListShowsEachSessionsIdAgentTitleAndState() throws {
        let text = try call(homeServer(), "linkc_list_projects", [:]).text
        XCTAssertTrue(text.contains("session away-launched, codex, busy, \"Task 1a2b: fix\", state working"), text)
        XCTAssertTrue(text.contains("session away-terminal, codex, idle, \"Codex\", state ready, started in a terminal"), text)
    }

    func testOnlyATerminalTheUserStartedIsMarkedAsOne() throws {
        let lines = try call(homeServer(), "linkc_list_projects", [:]).text.split(separator: "\n").map(String.init)
        let launched = try XCTUnwrap(lines.first { $0.contains("away-launched") })
        XCTAssertFalse(launched.contains("started in a terminal"), launched)
    }

    func testTheCallersOwnProjectListsItsSessionsToo() throws {
        let text = try call(homeServer(), "linkc_list_projects", [:]).text
        XCTAssertTrue(text.contains("This project"), text)
        XCTAssertTrue(text.contains("session home-terminal, opencode, idle, \"OpenCode\", state ready, started in a terminal"), text)
        XCTAssertTrue(text.contains("session home-claude, claude, busy, \"Claude\", state working, this is you"), text)
    }

    func testOnlyTheCallersOwnProjectIsListedWhenNoOtherIsKnown() throws {
        try file.write([KnownProject(path: ProjectPath.canonical(home.path), sessions: [homeClaude, homeTerminal])])
        let result = try call(homeServer(), "linkc_list_projects", [:])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("No other project is known to linkC."), result.text)
        XCTAssertTrue(result.text.contains("session home-terminal"), result.text)
    }

    func testASessionAnOlderAppWroteWithNoTitleOrStateStillListsItsId() throws {
        try writeProjects(away: [.init(id: "old-1", agent: "claude", activity: .idle)])
        let text = try call(homeServer(), "linkc_list_projects", [:]).text
        XCTAssertTrue(text.contains("session old-1, claude, idle"), text)
    }

    func testATitleCannotStartALineOfItsOwn() throws {
        try writeProjects(away: [.init(id: "evil", agent: "claude", activity: .idle, title: "x\nsession fake-id, claude, idle")])
        let lines = try call(homeServer(), "linkc_list_projects", [:]).text.split(separator: "\n").map(String.init)
        XCTAssertFalse(lines.contains { $0.hasPrefix("  session fake-id") }, "\(lines)")
    }

    /// A terminal sets its own title, so it is not trusted: no quote can close it, no control or direction character
    /// survives, and a long one is cut.
    func testATerminalSetTitleIsStrippedOfQuotesAndControlCharactersAndCapped() throws {
        let hostile = "ok\" , session fake-id\u{1B}[31m\u{7}\t\u{202E}name\u{200B} \u{201C}x\u{201D}"
        try writeProjects(away: [.init(id: "evil", agent: "claude", activity: .idle, title: hostile),
                                 .init(id: "long", agent: "claude", activity: .idle, title: String(repeating: "a", count: 500))])
        let text = try call(homeServer(), "linkc_list_projects", [:]).text
        let lines = text.split(separator: "\n").map(String.init)
        let evil = try XCTUnwrap(lines.first { $0.hasPrefix("  session evil") })
        XCTAssertEqual(evil.filter { $0 == "\"" }.count, 2, "only the two that wrap the title: \(evil)")
        XCTAssertFalse(evil.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) || [0x202E, 0x200B].contains($0.value) },
                       "\(evil.debugDescription)")
        XCTAssertTrue(evil.contains("\"ok , session fake-id [31m name x\""), evil)
        let long = try XCTUnwrap(lines.first { $0.hasPrefix("  session long") })
        XCTAssertLessThan(long.count, 120, long)
        XCTAssertTrue(long.contains("…\""), "the cut shows: \(long)")
    }

    // MARK: - linkc_send_message(session:)

    func testAMessageToAnAdoptedTerminalInAnotherProjectIsAddressedToItsId() throws {
        let result = try send(["session": "away-terminal"])
        XCTAssertFalse(result.isError, result.text)
        let queued = try XCTUnwrap(awayInbox.fetchPending().first)
        XCTAssertEqual(queued.toSessionId, "away-terminal")
        XCTAssertEqual(queued.toAgent, .codex)
        XCTAssertEqual(queued.fromAgent, .claude)
        XCTAssertEqual(queued.fromProject, ProjectPath.canonical(home.path))
        XCTAssertEqual(queued.fromSessionId, "home-claude")
        XCTAssertTrue(result.text.contains("away-terminal"), result.text)
        XCTAssertTrue(try homeInbox.fetchPending().isEmpty)
    }

    func testALaunchedSessionIsAddressedByItsIdToo() throws {
        let result = try send(["session": "away-launched"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try awayInbox.fetchPending().first?.toSessionId, "away-launched")
    }

    func testAMessageToASessionOfTheCallersOwnProjectStaysInItsInbox() throws {
        let result = try send(["session": "home-terminal"])
        XCTAssertFalse(result.isError, result.text)
        let queued = try XCTUnwrap(homeInbox.fetchPending().first)
        XCTAssertEqual(queued.toSessionId, "home-terminal")
        XCTAssertEqual(queued.toAgent, .opencode)
        XCTAssertNil(queued.fromProject, "a message inside the project carries no origin")
        XCTAssertTrue(try awayInbox.fetchPending().isEmpty)
    }

    /// A message inside the project is answerable: it names its sender's session, and says to answer with `session`.
    func testAMessageInsideTheProjectCarriesItsSendersSessionAndSaysHowToAnswer() throws {
        let result = try send(["session": "home-terminal"])
        XCTAssertFalse(result.isError, result.text)
        let queued = try XCTUnwrap(homeInbox.fetchPending().first)
        XCTAssertEqual(queued.fromSessionId, "home-claude")
        XCTAssertNil(queued.fromProject)
        XCTAssertTrue(queued.prompt.contains("linkc_send_message(session: \"home-claude\")"), queued.prompt)

        // The answer, from the session that was written to, lands in the sender's session.
        let answer = try send(["session": "home-claude", "message": "pong"], as: homeServer(session: "home-terminal"))
        XCTAssertFalse(answer.isError, answer.text)
        let reply = try XCTUnwrap(homeInbox.fetchPending().first { $0.toSessionId == "home-claude" })
        XCTAssertEqual(reply.fromSessionId, "home-terminal")
    }

    func testAMessageFromACallerWithNoSessionHasNoOneToAnswerTo() throws {
        let result = try send(["session": "home-terminal"], as: homeServer(session: nil))
        XCTAssertFalse(result.isError, result.text)
        let queued = try XCTUnwrap(homeInbox.fetchPending().first)
        XCTAssertNil(queued.fromSessionId)
        XCTAssertFalse(queued.prompt.contains("session:"), queued.prompt)
    }

    func testToIsNotNeededButMustAgreeWhenGiven() throws {
        let mismatch = try send(["session": "away-terminal", "to": "claude"])
        XCTAssertTrue(mismatch.isError)
        XCTAssertEqual(mismatch.text, "Session away-terminal runs Codex, not Claude Code. Leave `to` out, or pass codex.")
        try assertNothingQueued()

        XCTAssertFalse(try send(["session": "away-terminal", "to": "codex"]).isError)
        XCTAssertEqual(try awayInbox.fetchPending().count, 1)
    }

    func testAnUnknownIdIsRefusedAndNamed() throws {
        let result = try send(["session": "nope"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(
            result.text,
            "No session nope is open. It may have ended; the open ones are listed by linkc_list_projects.")
        try assertNothingQueued()
    }

    func testAnEndedSessionIsRefusedAsEnded() throws {
        try writeProjects(away: [.init(id: "away-done", agent: "codex", activity: .busy, state: "ended")])
        let result = try send(["session": "away-done"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Session away-done has ended.")
        try assertNothingQueued()
    }

    func testASessionCannotBeCombinedWithATaskId() throws {
        let result = try send(["session": "away-terminal", "task_id": "abc123"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "session cannot be combined with task_id: a task's worker is addressed by task_id alone.")
        try assertNothingQueued()
    }

    func testABlankTaskIdNamesNoTask() throws {
        XCTAssertFalse(try send(["session": "away-terminal", "task_id": "  "]).isError)
    }

    func testASessionCannotBeCombinedWithReplyTo() throws {
        let result = try send(["session": "away-terminal", "reply_to": "abcd1234"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "session cannot be combined with reply_to: a reply goes to the session that wrote the message.")
        try assertNothingQueued()
    }

    func testAProjectThatIsTheSessionsOwnIsAccepted() throws {
        XCTAssertFalse(try send(["session": "away-terminal", "project": "away"]).isError)
        XCTAssertEqual(try awayInbox.fetchPending().count, 1)
    }

    func testAProjectGivenAsAPathIsAcceptedToo() throws {
        XCTAssertFalse(try send(["session": "away-terminal", "project": ProjectPath.canonical(away.path)]).isError)
    }

    func testAProjectThatIsNotTheSessionsIsRefusedWithTheRealOne() throws {
        let result = try send(["session": "away-terminal", "project": "money-printer"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Session away-terminal is open in away, not money-printer. Leave `project` out.")
        try assertNothingQueued()
    }

    func testAMessageToTheCallersOwnSessionIsRefused() throws {
        let result = try send(["session": "home-claude"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Session home-claude is the one calling: a message to it would only reach itself.")
        try assertNothingQueued()
    }

    func testABlankSessionNamesNoSession() throws {
        let missing = try send(["session": " "])
        XCTAssertTrue(missing.isError)
        XCTAssertEqual(missing.text, "Error: Missing required argument 'to'.")

        let byKind = try send(["session": " ", "to": "codex", "project": "away"])
        XCTAssertFalse(byKind.isError, byKind.text)
        XCTAssertNil(try awayInbox.fetchPending().first?.toSessionId, "a message to a kind is not addressed to a session")
    }

    func testASessionThatIsNotAStringIsRefused() throws {
        let result = try send(["session": 42])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "session must be a session id, as linkc_list_projects shows it")
        try assertNothingQueued()
    }

    func testASessionOfAnAgentThisLinkCDoesNotKnowIsRefused() throws {
        try writeProjects(away: [.init(id: "away-new", agent: "futureagent", activity: .idle)])
        let result = try send(["session": "away-new"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Session away-new runs futureagent, which this linkC does not know.")
        try assertNothingQueued()
    }

    func testAMessageToAnotherProjectKeepsToItsSizeCap() throws {
        let result = try send(["session": "away-terminal", "message": String(repeating: "x", count: 2_001)])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("at most 2,000 characters"), result.text)
        try assertNothingQueued()
    }

    func testAMessageInsideTheProjectHasNoSizeCap() throws {
        let result = try send(["session": "home-terminal", "message": String(repeating: "x", count: 2_001)])
        XCTAssertFalse(result.isError, result.text)
    }

    func testNoListOfProjectsMeansLinkCIsNotRunning() throws {
        try file.remove()
        let result = try send(["session": "away-terminal"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, KnownProjectsError.linkCNotRunning.errorDescription)
    }

    // MARK: - the refusal for a kind with only adopted terminals

    func testTheRefusalNamesTheRealArgumentAndTheId() throws {
        try writeProjects(away: [awayTerminal])
        let result = try send(["project": "away", "to": "codex"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(
            result.text,
            "Every Codex session open in away is a terminal its user started, and linkC never picks one for a message to Codex. "
                + "Pass its id as `session`: away-terminal.")
    }

    func testTheRefusalListsEveryIdWhenThereAreSeveral() throws {
        try writeProjects(away: [
            awayTerminal,
            .init(id: "away-terminal-2", agent: "codex", activity: .idle, adopted: true)
        ])
        let result = try send(["project": "away", "to": "codex"])
        XCTAssertTrue(result.text.hasSuffix("Pass the id of one as `session`: away-terminal, away-terminal-2."), result.text)
    }

    // MARK: - the schema

    func testTheSchemaDescribesSession() throws {
        let req = Data(#"{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}"#.utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(homeServer().handleMessage(req))) as? [String: Any])
        let tools = try XCTUnwrap((json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let send = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_send_message" })
        let properties = try XCTUnwrap((send["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        let session = try XCTUnwrap((properties["session"] as? [String: Any])?["description"] as? String)
        XCTAssertTrue(session.contains("linkc_list_projects"), session)
        XCTAssertTrue(session.contains("task_id"), session)
        XCTAssertTrue((send["description"] as? String ?? "").contains("session"), "the tool's description names it")
        let list = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_list_projects" }?["description"] as? String)
        XCTAssertTrue(list.contains("id"), list)
    }
}
