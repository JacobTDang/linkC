import Foundation
import XCTest
@testable import LinkCKit

// MARK: - Fixture loading

/// Loads a real Claude Code hook payload captured under `Fixtures/`. Tries both a flat
/// and a `Fixtures`-nested resource layout, matching the convention used by KittyTests.
private func loadHookFixtureData(_ name: String) throws -> Data {
    let bundle = Bundle.module
    if let url = bundle.url(forResource: name, withExtension: "json") {
        return try Data(contentsOf: url)
    }
    if let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") {
        return try Data(contentsOf: url)
    }
    throw LinkCError.parse("test fixture \(name).json not found in test bundle")
}

// MARK: - HookEventDecoder

final class HookEventDecoderTests: XCTestCase {
    /// An empty or unexpanded `$LINKC_SESSION` names no session: the event must still reach its
    /// session through the conversation id, not be treated as addressed to a session that is gone.
    func testAnEmptyOrUnexpandedSessionHeaderNamesNoSession() throws {
        let body = try loadHookFixtureData("hook-Stop")
        for value in ["", "$LINKC_SESSION"] {
            let event = try XCTUnwrap(HookEventDecoder.decode(
                headers: ["X-LinkC-Event": "stop", "X-LinkC-Session": value], body: body))
            XCTAssertNil(event.linkcSessionId, "header value \(value.debugDescription)")
        }
    }

    /// The launch header says which process of the session sent the event.
    func testTheLaunchHeaderNamesTheProcess() throws {
        for (value, launch) in [("P1", "P1"), ("", nil), ("$LINKC_LAUNCH", nil)] as [(String, String?)] {
            let event = try XCTUnwrap(HookEventDecoder.decode(
                headers: ["X-LinkC-Event": "stop", "X-LinkC-Session": "L1", "x-linkc-launch": value], body: Data("{}".utf8)))
            XCTAssertEqual(event.launchId, launch, "header value \(value.debugDescription)")
        }
    }

    func testOnlyAReplacedProcessesEventIsStale() {
        func event(_ session: String?, _ launch: String?) -> HookEvent {
            HookEvent(kind: .sessionEnd, linkcSessionId: session, claudeSessionId: "c", cwd: nil, launchId: launch)
        }
        let launches = SessionLaunches()
        XCTAssertFalse(launches.isStale(event("L1", "P1")), "no launch of it is known")
        launches.begin("P1", of: "L1")
        launches.begin("P2", of: "L1")
        XCTAssertTrue(launches.isStale(event("L1", "P1")))
        XCTAssertFalse(launches.isStale(event("L1", "P2")))
        XCTAssertFalse(launches.isStale(event("L1", nil)))
        XCTAssertFalse(launches.isStale(event("L2", "P1")))
        launches.forget("L1")
        XCTAssertFalse(launches.isStale(event("L1", "P1")))
    }

    func testDecodesRealStopFixtureWithMatchingHeaders() throws {
        let body = try loadHookFixtureData("hook-Stop")
        let headers = ["X-LinkC-Event": "stop", "X-LinkC-Session": "L1"]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: body))

        XCTAssertEqual(event.kind, .stop)
        XCTAssertEqual(event.linkcSessionId, "L1")
        XCTAssertEqual(event.claudeSessionId, "7a29becc-2776-461b-a720-4c6ed80bb560")
        XCTAssertEqual(event.cwd, "/Users/jacobdang/Desktop/projects/linkC")
        XCTAssertEqual(
            event.transcriptPath,
            "/Users/jacobdang/.claude/projects/-Users-jacobdang-Desktop-projects-linkC/7a29becc-2776-461b-a720-4c6ed80bb560.jsonl",
            "transcript_path feeds the usage tracker"
        )
    }

    func testDecodesRealUserPromptSubmitFixture() throws {
        let body = try loadHookFixtureData("hook-UserPromptSubmit")
        let headers = ["X-LinkC-Event": "user_prompt_submit", "X-LinkC-Session": "L2"]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: body))

        XCTAssertEqual(event.kind, .userPromptSubmit)
        XCTAssertEqual(event.linkcSessionId, "L2")
        XCTAssertEqual(event.claudeSessionId, "7a29becc-2776-461b-a720-4c6ed80bb560")
        XCTAssertEqual(event.cwd, "/Users/jacobdang/Desktop/projects/linkC")
    }

    func testDecodesRealSessionEndFixture() throws {
        let body = try loadHookFixtureData("hook-SessionEnd")
        let headers = ["X-LinkC-Event": "session_end", "X-LinkC-Session": "L3"]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: body))

        XCTAssertEqual(event.kind, .sessionEnd)
        XCTAssertEqual(event.claudeSessionId, "7a29becc-2776-461b-a720-4c6ed80bb560")
        XCTAssertEqual(event.cwd, "/Users/jacobdang/Desktop/projects/linkC")
    }

    func testHeaderLookupIsCaseInsensitive() throws {
        let body = try loadHookFixtureData("hook-Stop")
        let headers = ["x-linkc-event": "stop", "x-linkc-session": "L1"]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: body))

        XCTAssertEqual(event.kind, .stop)
        XCTAssertEqual(event.linkcSessionId, "L1")
    }

    func testUnknownEventHeaderReturnsNil() throws {
        let body = try loadHookFixtureData("hook-Stop")
        let headers = ["X-LinkC-Event": "not_a_real_event", "X-LinkC-Session": "L1"]

        XCTAssertNil(HookEventDecoder.decode(headers: headers, body: body))
    }

    func testMissingEventHeaderReturnsNil() throws {
        let body = try loadHookFixtureData("hook-Stop")

        XCTAssertNil(HookEventDecoder.decode(headers: ["X-LinkC-Session": "L1"], body: body))
    }

    func testEmptySessionHeaderNormalizesToNil() throws {
        let body = try loadHookFixtureData("hook-Stop")
        let headers = ["X-LinkC-Event": "stop", "X-LinkC-Session": ""]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: body))

        XCTAssertNil(event.linkcSessionId, "empty X-LinkC-Session must normalize to nil (external session)")
    }

    func testMalformedBodyStillYieldsEventFromValidHeaders() throws {
        let headers = ["X-LinkC-Event": "session_end", "X-LinkC-Session": "L1"]

        let event = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: Data("not json at all".utf8)))

        XCTAssertEqual(event.kind, .sessionEnd, "only the event KIND from our header is required")
        XCTAssertEqual(event.linkcSessionId, "L1")
        XCTAssertNil(event.claudeSessionId)
        XCTAssertNil(event.cwd)
    }

    /// A subagent's tool events carry `agent_id`; the main conversation's do not. The subagent
    /// body is built from the documented common input fields, not captured.
    func testDecodesTheSubagentIdOnlyWhenPresent() throws {
        let subagentBody = Data(#"{"session_id":"s1","cwd":"/tmp","hook_event_name":"PostToolUse","tool_name":"Bash","agent_id":"agent-7","agent_type":"general-purpose"}"#.utf8)
        let subagent = HookEventDecoder.decode(headers: ["X-LinkC-Event": "tool_finished", "X-LinkC-Session": "L1"], body: subagentBody)
        XCTAssertEqual(subagent?.agentId, "agent-7")

        let mainTurn = try XCTUnwrap(HookEventDecoder.decode(headers: ["X-LinkC-Event": "stop", "X-LinkC-Session": "L1"], body: loadHookFixtureData("hook-Stop")))
        XCTAssertNil(mainTurn.agentId)
    }

    // MARK: File tools

    /// The payload fields a tool call carries on Claude Code 2.1.354.
    private func toolEvent(
        _ tool: String, input: String, hook: String = "PostToolUse", cwd: String = "/repo"
    ) throws -> HookEvent {
        let body = #"{"session_id":"s1","cwd":"\#(cwd)","hook_event_name":"\#(hook)","tool_name":"\#(tool)","tool_input":\#(input),"tool_use_id":"t1"}"#
        return try XCTUnwrap(HookEventDecoder.decode(
            headers: ["X-LinkC-Event": "tool_finished", "X-LinkC-Session": "L1"], body: Data(body.utf8)))
    }

    func testDecodesWhichFileAToolReadOrEdited() throws {
        XCTAssertEqual(try toolEvent("Read", input: #"{"file_path":"/repo/a"}"#).fileTouch, FileTouch(kind: .read, path: "/repo/a"))
        XCTAssertEqual(try toolEvent("Edit", input: #"{"file_path":"/repo/a"}"#).fileTouch, FileTouch(kind: .edit, path: "/repo/a"))
        XCTAssertEqual(try toolEvent("Write", input: #"{"file_path":"/repo/a"}"#).fileTouch, FileTouch(kind: .edit, path: "/repo/a"))
        XCTAssertEqual(
            try toolEvent("NotebookEdit", input: #"{"notebook_path":"/repo/n.ipynb"}"#).fileTouch,
            FileTouch(kind: .edit, path: "/repo/n.ipynb"))
        XCTAssertEqual(try toolEvent("Read", input: #"{"file_path":"/repo/a"}"#).contextEvent, .postToolUse)
    }

    func testAFailedToolTouchedNoFileButCanStillBeAnswered() throws {
        let event = try toolEvent("Edit", input: #"{"file_path":"/repo/a"}"#, hook: "PostToolUseFailure")
        XCTAssertNil(event.fileTouch)
        XCTAssertEqual(event.contextEvent, .postToolUseFailure)
        XCTAssertNil(event.unreadable)
    }

    func testOneFileHasOnePathHoweverItIsSpelled() throws {
        for (spelled, cwd) in [("src/a", "/repo"), ("./src/a", "/repo"), ("/repo/x/../src//a", "/repo"), ("../src/a", "/repo/x")] {
            XCTAssertEqual(try toolEvent("Read", input: #"{"file_path":"\#(spelled)"}"#, cwd: cwd).fileTouch?.path, "/repo/src/a", spelled)
        }
        XCTAssertEqual(try toolEvent("Read", input: #"{"file_path":"/private/tmp/a"}"#).fileTouch?.path, "/tmp/a")
        XCTAssertEqual(try toolEvent("Read", input: #"{"file_path":"/private/notes"}"#).fileTouch?.path, "/private/notes")
    }

    /// Another tool's input is its own business, whatever types it uses: it must not cost the event its ids.
    func testAnotherToolsInputIsNotRead() throws {
        let event = try toolEvent("mcp__x__y", input: #"{"file_path":7}"#)
        XCTAssertNil(event.fileTouch)
        XCTAssertNil(event.unreadable)
        XCTAssertEqual(event.claudeSessionId, "s1")
    }

    func testAFileToolWithoutItsPathIsUnreadableAndKeepsTheRestOfTheEvent() throws {
        for input in ["{}", #"{"file_path":7}"#, "[]"] {
            let event = try toolEvent("Read", input: input)
            XCTAssertNil(event.fileTouch)
            XCTAssertEqual(event.unreadable, "Read names no file_path", input)
            XCTAssertEqual(event.claudeSessionId, "s1")
            XCTAssertEqual(event.contextEvent, .postToolUse)
        }
    }

    func testATranslatedEventThatCannotBeAnsweredSaysWhy() throws {
        let headers = ["X-LinkC-Event": "tool_finished", "X-LinkC-Session": "L1"]
        let notJSON = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: Data("nope".utf8)))
        XCTAssertEqual(notJSON.unreadable, "the body is not the JSON object linkC expects")
        let renamed = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: Data(#"{"hook_event_name":"ToolDone"}"#.utf8)))
        XCTAssertEqual(renamed.unreadable, "hook_event_name is not one linkC can answer")
        let noTool = try XCTUnwrap(HookEventDecoder.decode(headers: headers, body: Data(#"{"hook_event_name":"PostToolUse"}"#.utf8)))
        XCTAssertEqual(noTool.unreadable, "the tool call has no tool_name")
        let stop = try XCTUnwrap(HookEventDecoder.decode(headers: ["X-LinkC-Event": "stop"], body: loadHookFixtureData("hook-Stop")))
        XCTAssertNil(stop.unreadable, "linkC never answers a Stop")
        XCTAssertNil(stop.contextEvent)
        let prompt = try XCTUnwrap(HookEventDecoder.decode(
            headers: ["X-LinkC-Event": "user_prompt_submit"], body: loadHookFixtureData("hook-UserPromptSubmit")))
        XCTAssertEqual(prompt.contextEvent, .userPromptSubmit)
        XCTAssertNil(prompt.unreadable)
    }
}

// MARK: - SettingsComposer

final class SettingsComposerTests: XCTestCase {
    private let statusFile = URL(fileURLWithPath: "/Users/x/Library/Application Support/linkC/status-lines/S1.line")

    func testLinkcHooksNotificationHasExactlyTwoMatcherEntriesWithRightTokens() throws {
        let hooks = SettingsComposer.linkcHooks(port: 4567, token: "tok-test")

        let notification = try XCTUnwrap(hooks["Notification"] as? [[String: Any]])
        XCTAssertEqual(notification.count, 2)

        let matchers = Set(notification.compactMap { $0["matcher"] as? String })
        XCTAssertEqual(matchers, ["permission_prompt", "idle_prompt"])

        for block in notification {
            let matcher = try XCTUnwrap(block["matcher"] as? String)
            let entries = try XCTUnwrap(block["hooks"] as? [[String: Any]])
            XCTAssertEqual(entries.count, 1)
            let entry = entries[0]
            XCTAssertEqual(entry["type"] as? String, "http")
            XCTAssertEqual(entry["url"] as? String, "http://127.0.0.1:4567/hook")
            XCTAssertEqual(entry["allowedEnvVars"] as? [String], ["LINKC_SESSION", "LINKC_LAUNCH"])

            let entryHeaders = try XCTUnwrap(entry["headers"] as? [String: String])
            XCTAssertEqual(entryHeaders["X-LinkC-Session"], "$LINKC_SESSION")
            switch matcher {
            case "permission_prompt": XCTAssertEqual(entryHeaders["X-LinkC-Event"], "notification_permission")
            case "idle_prompt": XCTAssertEqual(entryHeaders["X-LinkC-Event"], "notification_idle")
            default: XCTFail("unexpected matcher \(matcher)")
            }
        }
    }

    func testLinkcHooksSingleEntryEventsPointAtTheGivenPort() throws {
        let hooks = SettingsComposer.linkcHooks(port: 9, token: "tok-test")
        let singleEntryEvents: [(key: String, kind: HookEventKind)] = [
            ("UserPromptSubmit", .userPromptSubmit),
            ("Stop", .stop),
            ("SessionEnd", .sessionEnd),
            ("PostToolUse", .toolFinished),
            ("PostToolUseFailure", .toolFinished),
        ]

        for (key, kind) in singleEntryEvents {
            let blocks = try XCTUnwrap(hooks[key] as? [[String: Any]], "\(key) missing")
            XCTAssertEqual(blocks.count, 1)
            XCTAssertNil(blocks[0]["matcher"], "\(key) should have no matcher")

            let entries = try XCTUnwrap(blocks[0]["hooks"] as? [[String: Any]])
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries[0]["url"] as? String, "http://127.0.0.1:9/hook")
            XCTAssertEqual(entries[0]["allowedEnvVars"] as? [String], ["LINKC_SESSION", "LINKC_LAUNCH"])

            let entryHeaders = try XCTUnwrap(entries[0]["headers"] as? [String: String])
            XCTAssertEqual(entryHeaders["X-LinkC-Event"], kind.rawValue)
        }
    }

    /// Claude Code never sends an `http` SessionStart hook, so SessionStart is the one linkC hook that
    /// is a command (`SessionStartCommandLiveTests` runs it). It fires on a start, a resume and a clear,
    /// never after a compaction: that can come mid-turn, and the session is not ready then.
    func testSessionStartIsACommandHook() throws {
        let hooks = SettingsComposer.linkcHooks(port: 9, token: "tok-test")

        let blocks = try XCTUnwrap(hooks["SessionStart"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0]["matcher"] as? String, "startup|resume|clear")
        let entries = try XCTUnwrap(blocks[0]["hooks"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0]["type"] as? String, "command")
        XCTAssertNil(entries[0]["url"])
        XCTAssertNotNil(entries[0]["command"] as? String)
    }

    /// Settings > Servers switches a server off for the session; what the user's settings deny stays denied.
    func testServersSwitchedOffAreDeniedOnTopOfTheUsersOwn() throws {
        func denied(_ off: [String]) throws -> [[String: String]]? {
            let data = try SettingsComposer.compose(
                userSettings: Data(#"{"deniedMcpServers":[{"serverName":"theirs"}]}"#.utf8), projectSettings: nil,
                port: 1, token: "t", statusLineFile: URL(fileURLWithPath: "/tmp/status"), deniedToolServers: off)
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["deniedMcpServers"] as? [[String: String]]
        }
        XCTAssertEqual(try denied(["sums"]), [["serverName": "theirs"], ["serverName": "sums"]])
        XCTAssertEqual(try denied([]), [["serverName": "theirs"]])
    }

    func testComposeAppendsLinkcStopHookToExistingUserStopHookAndPreservesModel() throws {
        let userJSON = """
        {
          "model": "claude-opus-4",
          "hooks": {
            "Stop": [
              { "hooks": [ { "type": "command", "command": "echo hi" } ] }
            ]
          }
        }
        """
        let userData = Data(userJSON.utf8)

        let composed = try SettingsComposer.compose(userSettings: userData, projectSettings: nil, port: 4321, token: "tok-test", statusLineFile: statusFile)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: composed) as? [String: Any])

        XCTAssertEqual(decoded["model"] as? String, "claude-opus-4", "compose must preserve unrelated user settings")

        let hooks = try XCTUnwrap(decoded["hooks"] as? [String: Any])
        let stopBlocks = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])
        XCTAssertEqual(stopBlocks.count, 2, "the user's Stop hook must survive alongside linkC's, not be clobbered")

        let userBlockSurvived = stopBlocks.contains { block in
            guard let entries = block["hooks"] as? [[String: Any]] else { return false }
            return entries.contains { $0["type"] as? String == "command" && $0["command"] as? String == "echo hi" }
        }
        XCTAssertTrue(userBlockSurvived, "user's original Stop hook must still be present")

        let linkcBlockAppended = stopBlocks.contains { block in
            guard let entries = block["hooks"] as? [[String: Any]] else { return false }
            return entries.contains { $0["type"] as? String == "http" && $0["url"] as? String == "http://127.0.0.1:4321/hook" }
        }
        XCTAssertTrue(linkcBlockAppended, "linkC's Stop hook must be appended")
    }

    func testComposeConcatenatesUserAndProjectHooksForTheSameEventPlusLinkc() throws {
        // Both user AND project define a Stop hook. A naive deep merge would let the
        // project's Stop array clobber the user's; compose must keep BOTH, then append
        // linkC's own — three Stop entries in total.
        let userData = Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-stop"}]}]}}"#.utf8)
        let projectData = Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"project-stop"}]}]}}"#.utf8)

        let composed = try SettingsComposer.compose(userSettings: userData, projectSettings: projectData, port: 4321, token: "tok-test", statusLineFile: statusFile)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: composed) as? [String: Any])
        let hooks = try XCTUnwrap(decoded["hooks"] as? [String: Any])
        let stopBlocks = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])

        XCTAssertEqual(stopBlocks.count, 3, "user + project + linkC Stop hooks must all survive")

        func hasCommand(_ command: String) -> Bool {
            stopBlocks.contains { block in
                guard let entries = block["hooks"] as? [[String: Any]] else { return false }
                return entries.contains { $0["type"] as? String == "command" && $0["command"] as? String == command }
            }
        }
        XCTAssertTrue(hasCommand("user-stop"), "user's Stop hook must survive when project also defines Stop")
        XCTAssertTrue(hasCommand("project-stop"), "project's Stop hook must survive")

        let linkcAppended = stopBlocks.contains { block in
            guard let entries = block["hooks"] as? [[String: Any]] else { return false }
            return entries.contains { $0["type"] as? String == "http" && $0["url"] as? String == "http://127.0.0.1:4321/hook" }
        }
        XCTAssertTrue(linkcAppended, "linkC's Stop hook must be appended alongside user + project")
    }

    func testComposeWithNilSettingsStillProducesLinkcHooks() throws {
        let composed = try SettingsComposer.compose(userSettings: nil, projectSettings: nil, port: 1111, token: "tok-test", statusLineFile: statusFile)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: composed) as? [String: Any])
        let hooks = try XCTUnwrap(decoded["hooks"] as? [String: Any])

        XCTAssertNotNil(hooks["Stop"])
        XCTAssertNotNil(hooks["Notification"])
    }

    func testComposeDeepMergesProjectOverUserAndKeepsBothModelAndHooks() throws {
        let userData = Data(#"{"model": "user-model", "other": {"a": 1, "b": 2}}"#.utf8)
        let projectData = Data(#"{"model": "project-model", "other": {"b": 3}}"#.utf8)

        let composed = try SettingsComposer.compose(userSettings: userData, projectSettings: projectData, port: 55, token: "tok-test", statusLineFile: statusFile)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: composed) as? [String: Any])

        XCTAssertEqual(decoded["model"] as? String, "project-model", "project settings take precedence over user")
        let other = try XCTUnwrap(decoded["other"] as? [String: Any])
        XCTAssertEqual(other["a"] as? Int, 1, "keys only present in user settings must survive the merge")
        XCTAssertEqual(other["b"] as? Int, 3, "project wins on conflicting keys")
    }

    private func composedStatusLine(user: String? = nil, project: String? = nil, local: String? = nil) throws -> [String: Any]? {
        let composed = try SettingsComposer.compose(
            userSettings: user.map { Data($0.utf8) }, projectSettings: project.map { Data($0.utf8) },
            projectLocalSettings: local.map { Data($0.utf8) }, port: 4242, token: "tok-test", statusLineFile: statusFile)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: composed) as? [String: Any])
        return decoded["statusLine"] as? [String: Any]
    }

    /// Golden: the command is shell builtins only — `read`, `[`, `printf` and a redirect — so the
    /// shell the agent CLI already starts is the only process a status refresh costs. It writes the
    /// one line of JSON the CLI sends into the session's file, prints nothing, and leaves an
    /// earlier report alone when nothing arrives.
    func testComposeAddsASilentStatusLineWritingToTheSessionFile() throws {
        let statusLine = try XCTUnwrap(try composedStatusLine())
        XCTAssertEqual(statusLine["type"] as? String, "command")
        XCTAssertEqual(
            statusLine["command"] as? String,
            #"{ IFS= read -r l; [ -z "$l" ] || printf '%s\n' "$l" >'/Users/x/Library/Application Support/linkC/status-lines/S1.line'; } 2>/dev/null"#)
    }

    func testTheStatusLineCommandQuotesAPathWithAQuoteInIt() {
        let command = SettingsComposer.statusLineCommand(writingTo: URL(fileURLWithPath: "/Users/o'brien/s 1.line"))
        XCTAssertTrue(command.contains(#">'/Users/o'\''brien/s 1.line';"#), command)
    }

    func testTheStatusLineNoLongerCarriesTheHookToken() throws {
        let command = try XCTUnwrap(try composedStatusLine()?["command"] as? String)
        XCTAssertFalse(command.contains("tok-test"))
        XCTAssertFalse(command.contains("curl"))
        XCTAssertFalse(command.contains("4242"))
    }

    /// What a launch gets when a layer sets its own status line: linkC's writer, then the user's
    /// command, fed the same line, in a group of its own on lines of its own.
    private func passedThrough(_ userCommand: String) -> String {
        SettingsComposer.statusLineCommand(writingTo: statusFile) + #"; { printf '%s\n' "$l"; } 2>/dev/null | {"# + "\n" + userCommand + "\n}"
    }

    /// Golden: the CLI's status JSON goes into the session's file first, then the user's own command
    /// runs on the same input, so their status line looks and works as it does without linkC. Every
    /// other key of their `statusLine` is kept.
    func testComposeWrapsTheUsersOwnStatusLineAndKeepsItsOtherKeys() throws {
        let statusLine = try XCTUnwrap(try composedStatusLine(
            user: #"{"statusLine": {"type": "command", "command": "X", "padding": 2}}"#))
        XCTAssertEqual(statusLine["type"] as? String, "command")
        XCTAssertEqual(statusLine["padding"] as? Int, 2)
        XCTAssertEqual(statusLine["command"] as? String, #"""
            { IFS= read -r l; [ -z "$l" ] || printf '%s\n' "$l" >'/Users/x/Library/Application Support/linkC/status-lines/S1.line'; } 2>/dev/null; { printf '%s\n' "$l"; } 2>/dev/null | {
            X
            }
            """#)
    }

    func testComposeWrapsTheProjectsOwnStatusLine() throws {
        let statusLine = try composedStatusLine(project: #"{"statusLine": {"type": "command", "command": "./sl.sh"}}"#)
        XCTAssertEqual(statusLine?["command"] as? String, passedThrough("./sl.sh"))
    }

    /// Claude applies the project's local settings itself, under `--settings`: the status line
    /// linkC writes beats it, so linkC's has to run it.
    func testComposeWrapsTheProjectsLocalStatusLine() throws {
        let statusLine = try composedStatusLine(local: #"{"statusLine": {"type": "command", "command": "./mine.sh"}}"#)
        XCTAssertEqual(statusLine?["command"] as? String, passedThrough("./mine.sh"))
    }

    /// The CLI applies project local over project over user. The statusLine of the highest layer that
    /// sets one is the one passed through, whole: nothing of a lower layer's is mixed into it.
    func testTheHighestLayerWithAStatusLineIsTheOnePassedThrough() throws {
        let user = #"{"statusLine": {"type": "command", "command": "user", "padding": 1}}"#
        let project = #"{"statusLine": {"type": "command", "command": "project"}}"#
        let local = #"{"statusLine": {"type": "command", "command": "local"}}"#

        XCTAssertEqual(try composedStatusLine(user: user, project: project, local: local)?["command"] as? String, passedThrough("local"))
        XCTAssertEqual(try composedStatusLine(user: user, project: project)?["command"] as? String, passedThrough("project"))
        XCTAssertEqual(try composedStatusLine(user: user, local: local)?["command"] as? String, passedThrough("local"))
        let projectOverUser = try XCTUnwrap(try composedStatusLine(user: user, project: project))
        XCTAssertNil(projectOverUser["padding"], "a lower layer's other keys are not the project's")
    }

    /// An explicit `null` sets nothing, so the layers below it still count.
    func testANullStatusLineFallsThroughToTheLayerBelow() throws {
        let null = #"{"statusLine": null}"#
        let user = #"{"statusLine": {"type": "command", "command": "user"}}"#
        let project = #"{"statusLine": {"type": "command", "command": "project"}}"#

        XCTAssertEqual(try composedStatusLine(user: user, project: project, local: null)?["command"] as? String, passedThrough("project"))
        XCTAssertEqual(try composedStatusLine(user: user, project: null, local: null)?["command"] as? String, passedThrough("user"))
        XCTAssertEqual(try composedStatusLine(user: user, project: null)?["command"] as? String, passedThrough("user"))
    }

    /// With no layer's own, or only `null`s, the line is linkC's silent writer, as it always was.
    func testNullStatusLinesEverywhereLeaveLinkCsSilentWriter() throws {
        let null = #"{"statusLine": null}"#
        let silent = SettingsComposer.statusLineCommand(writingTo: statusFile)

        XCTAssertEqual(try composedStatusLine(user: null)?["command"] as? String, silent)
        XCTAssertEqual(try composedStatusLine(project: null)?["command"] as? String, silent)
        XCTAssertEqual(try composedStatusLine(local: null)?["command"] as? String, silent)
        XCTAssertEqual(try composedStatusLine(user: null, project: null, local: null)?["command"] as? String, silent)
    }

    /// A `statusLine` with no command to run is a configuration error, named by layer, not a status
    /// line to guess a command for. Only the layer the CLI would use is checked.
    func testAnOwnStatusLineWithoutACommandNamesItsLayerAndThrows() {
        let broken = [#"{"type": "command"}"#, #""echo hi""#, #"{"command": 5}"#, #"{"command": null}"#, "[]", "7"]
        for statusLine in broken {
            let settings = #"{"statusLine": \#(statusLine)}"#
            XCTAssertThrowsError(try composedStatusLine(user: settings), statusLine) {
                XCTAssertEqual($0 as? LinkCError, .parse("the user settings' statusLine has no command"), statusLine)
            }
            XCTAssertThrowsError(try composedStatusLine(project: settings), statusLine) {
                XCTAssertEqual($0 as? LinkCError, .parse("the project settings' statusLine has no command"), statusLine)
            }
            XCTAssertThrowsError(try composedStatusLine(local: settings), statusLine) {
                XCTAssertEqual($0 as? LinkCError, .parse("the project local settings' statusLine has no command"), statusLine)
            }
        }
    }

    /// The message says which settings file holds the status line, when the caller knows its path.
    func testACommandlessStatusLineNamesItsFileWhenTheCallerKnowsIt() {
        let files = (user: URL(fileURLWithPath: "/h/.claude/settings.json"),
                     project: URL(fileURLWithPath: "/p/.claude/settings.json"),
                     projectLocal: URL(fileURLWithPath: "/p/.claude/settings.local.json"))
        let broken = Data(#"{"statusLine": {"type": "command"}}"#.utf8)
        func message(user: Data? = nil, project: Data? = nil, local: Data? = nil) -> String? {
            do {
                _ = try SettingsComposer.compose(
                    userSettings: user, projectSettings: project, projectLocalSettings: local,
                    port: 4242, token: "tok-test", statusLineFile: statusFile, files: files)
                return nil
            } catch {
                return (error as? LinkCError).flatMap { if case .parse(let text) = $0 { text } else { nil } }
            }
        }

        XCTAssertEqual(message(user: broken), "the user settings' statusLine has no command (/h/.claude/settings.json)")
        XCTAssertEqual(message(project: broken), "the project settings' statusLine has no command (/p/.claude/settings.json)")
        XCTAssertEqual(message(local: broken),
                       "the project local settings' statusLine has no command (/p/.claude/settings.local.json)")
    }

    /// A command that is empty or only whitespace says the user has no status line of their own, so
    /// linkC adds its silent writer, as when no layer sets one.
    func testABlankStatusLineCommandLeavesLinkCsSilentWriter() throws {
        let silent = SettingsComposer.statusLineCommand(writingTo: statusFile)
        for command in [#""""#, #"" ""#, #""\n\t \n""#] {
            let blank = #"{"statusLine": {"type": "command", "command": \#(command), "padding": 2}}"#
            for statusLine in [try composedStatusLine(user: blank), try composedStatusLine(project: blank),
                               try composedStatusLine(local: blank)] {
                XCTAssertEqual(statusLine?["command"] as? String, silent, command)
                XCTAssertEqual(statusLine?["type"] as? String, "command", command)
                XCTAssertNil(statusLine?["padding"], "the writer is linkC's own, not the blank one with its other keys")
            }
        }
    }

    /// The highest layer that sets a status line decides, and a blank command is a status line set
    /// to nothing: no layer below it is run in its place.
    func testABlankStatusLineCommandInAHigherLayerBeatsTheLayerBelow() throws {
        let hud = #"{"statusLine": {"type": "command", "command": "~/hud.sh"}}"#
        let blank = #"{"statusLine": {"type": "command", "command": "  "}}"#
        let silent = SettingsComposer.statusLineCommand(writingTo: statusFile)

        XCTAssertEqual(try composedStatusLine(user: hud, project: blank)?["command"] as? String, silent)
        XCTAssertEqual(try composedStatusLine(user: hud, project: hud, local: blank)?["command"] as? String, silent)
        // A blank command below a working one is not the CLI's to run.
        XCTAssertEqual(try composedStatusLine(user: blank, project: hud)?["command"] as? String, passedThrough("~/hud.sh"))
    }

    func testABrokenStatusLineBelowAWorkingOneIsNotTheCLIsToRun() throws {
        let broken = #"{"statusLine": {"type": "command"}}"#
        let local = #"{"statusLine": {"type": "command", "command": "local"}}"#
        XCTAssertEqual(try composedStatusLine(user: broken, local: local)?["command"] as? String, passedThrough("local"))
    }

    func testMalformedJSONInAnyLayerFailsLoudEvenBesideAnOwnStatusLine() {
        let own = #"{"statusLine": {"type": "command", "command": "x"}}"#
        XCTAssertThrowsError(try composedStatusLine(user: "{"))
        XCTAssertThrowsError(try composedStatusLine(project: "{"))
        XCTAssertThrowsError(try composedStatusLine(local: "{"))
        XCTAssertThrowsError(try composedStatusLine(user: own, local: "{"))
    }
}

// MARK: - HookServer (real loopback end-to-end)

final class HookServerTests: XCTestCase {
    /// `onEvent` is a plain synchronous `@Sendable` callback (not `async`), so a
    /// lock-guarded box — rather than an actor hopped into via an unstructured `Task` —
    /// is what preserves the guarantee that recording completes strictly before the
    /// server goes on to send its HTTP response.
    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [HookEvent] = []

        func record(_ event: HookEvent) {
            lock.lock()
            stored.append(event)
            lock.unlock()
        }

        var all: [HookEvent] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private final class ReadingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [AgentUsage] = []

        func record(_ reading: AgentUsage) {
            lock.lock()
            stored.append(reading)
            lock.unlock()
        }

        var all: [AgentUsage] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
    }

    private func postStatusLine(port: UInt16, token: String?, body: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hook")!)
        request.httpMethod = "POST"
        request.setValue("status_line", forHTTPHeaderField: "X-LinkC-Event")
        if let token { request.setValue(token, forHTTPHeaderField: "X-LinkC-Token") }
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    private let rateLimitsBody = #"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000},"seven_day":{"used_percentage":92,"resets_at":1790017200}}}"#

    func testEndToEndLoopbackDeliversDecodedEventAndRespondsOKWithEmptyJSONBody() async throws {
        let server = HookServer.forTesting()
        let box = EventBox()
        server.onEvent = { box.record($0) }
        try server.start()
        defer { server.stop() }

        XCTAssertNotEqual(server.port, 0, "start() must resolve the OS-assigned ephemeral port")

        let fixtureBody = try loadHookFixtureData("hook-Stop")
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hook")!)
        request.httpMethod = "POST"
        request.setValue("stop", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue("L1", forHTTPHeaderField: "X-LinkC-Session")
        request.httpBody = fixtureBody

        let (data, response) = try await URLSession.shared.data(for: request)

        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "{}")

        let events = box.all
        XCTAssertEqual(events.count, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.kind, .stop)
        XCTAssertEqual(event.linkcSessionId, "L1")
        XCTAssertEqual(event.claudeSessionId, "7a29becc-2776-461b-a720-4c6ed80bb560")
        XCTAssertEqual(event.cwd, "/Users/jacobdang/Desktop/projects/linkC")
    }

    func testUnrecognizedEventStillRespondsOKAndNeverFiresCallback() async throws {
        let server = HookServer.forTesting()
        let box = EventBox()
        server.onEvent = { box.record($0) }
        try server.start()
        defer { server.stop() }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hook")!)
        request.httpMethod = "POST"
        request.setValue("not_a_real_event", forHTTPHeaderField: "X-LinkC-Event")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await URLSession.shared.data(for: request)

        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200, "must never deny/block a Claude turn, even for an event we don't recognize")
        XCTAssertEqual(String(data: data, encoding: .utf8), "{}")
        XCTAssertTrue(box.all.isEmpty)
    }

    func testOversizedRequestIsDroppedInsteadOfBufferedUnbounded() async throws {
        // Tight cap so the test needn't send a real megabyte. A request whose body (and
        // declared Content-Length) exceeds the cap must be dropped — no response, no event —
        // rather than buffered without bound.
        let server = HookServer.forTesting(maxRequestBytes: 1024)
        let box = EventBox()
        server.onEvent = { box.record($0) }
        try server.start()
        defer { server.stop() }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hook")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("stop", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue("L1", forHTTPHeaderField: "X-LinkC-Session")
        request.httpBody = Data(count: 4096) // 4 KiB body ≫ 1 KiB cap

        do {
            _ = try await URLSession.shared.data(for: request)
            XCTFail("server must drop an oversized request, not respond to it")
        } catch {
            // expected: the server cancels the connection, so the client sees it drop.
        }

        XCTAssertTrue(box.all.isEmpty, "an oversized request must never decode into an event")
    }

    func testATokenedStatusLineDeliversClaudesLimitsAndNoSessionEvent() async throws {
        let server = HookServer.forTesting()
        server.requiredToken = "tok"
        let events = EventBox()
        let readings = ReadingBox()
        server.onEvent = { events.record($0) }
        server.onStatusLine = { readings.record($0) }
        try server.start()
        defer { server.stop() }

        let (data, response) = try await postStatusLine(port: server.port, token: "tok", body: rateLimitsBody)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "{}")
        XCTAssertEqual(readings.all.count, 1)
        XCTAssertEqual(readings.all.first?.windows.map(\.usedPercent), [66, 92])
        XCTAssertTrue(events.all.isEmpty, "a status line report is not a session event")
    }

    /// The other half of `ClaudeUsageStatusLineReader`'s job (in `LinkCKitTests/MCPServerUsageTests.swift`):
    /// a decoded reading is also cached to disk, raw, so `linkc-mcp` — a separate process with no
    /// access to `onStatusLine` — can read the same figure the sidebar shows.
    func testATokenedStatusLineIsCachedToDiskForTheSeparateMCPProcessToRead() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-status-line-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let server = HookServer(port: 0, statusLineCacheURL: cacheURL)
        server.requiredToken = "tok"
        try server.start()
        defer { server.stop() }

        _ = try await postStatusLine(port: server.port, token: "tok", body: rateLimitsBody)

        let cached = try Data(contentsOf: cacheURL)
        XCTAssertEqual(cached, Data(rateLimitsBody.utf8))
    }

    /// The file feed hands over a report it has already decoded: it reaches `onStatusLine` and the
    /// disk cache exactly as a posted one does, with no listener involved.
    func testAStatusReportAcceptedDirectlyIsDeliveredAndCached() throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-status-line-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let server = HookServer(port: 0, statusLineCacheURL: cacheURL)
        let readings = ReadingBox()
        server.onStatusLine = { readings.record($0) }
        let body = Data(rateLimitsBody.utf8)
        let reading = try XCTUnwrap(ClaudeRateLimits.decode(body, receivedAt: Date()))

        server.acceptStatusLine(body: body, reading: reading)

        XCTAssertEqual(readings.all, [reading])
        XCTAssertEqual(try Data(contentsOf: cacheURL), body)
    }

    /// The server closes each connection after its one response, so it must say so. An HTTP/1.1
    /// response without `Connection: close` tells the client the socket stays open, and a client
    /// that pools connections (URLSession) sends its next request down the closed socket and gets
    /// "the network connection was lost".
    func testEveryResponseSaysTheConnectionCloses() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-status-line-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let server = HookServer(port: 0, statusLineCacheURL: cacheURL)
        server.requiredToken = "tok"
        try server.start()
        defer { server.stop() }

        let (_, response) = try await postStatusLine(port: server.port, token: "tok", body: rateLimitsBody)

        XCTAssertEqual(response.value(forHTTPHeaderField: "Connection")?.lowercased(), "close")
    }

    /// A body that decodes to nothing useful (no `rate_limits`) must not overwrite a previously
    /// cached reading with an empty one — only a body that actually carries limits is cached.
    func testAStatusLineWithoutRateLimitsDoesNotOverwriteTheCache() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-status-line-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let server = HookServer(port: 0, statusLineCacheURL: cacheURL)
        server.requiredToken = "tok"
        try server.start()
        defer { server.stop() }

        _ = try await postStatusLine(port: server.port, token: "tok", body: rateLimitsBody)
        _ = try await postStatusLine(port: server.port, token: "tok", body: #"{"session_id":"c1"}"#)

        let cached = try Data(contentsOf: cacheURL)
        XCTAssertEqual(cached, Data(rateLimitsBody.utf8), "a windowless body must not clobber the last real reading")
    }

    func testAStatusLineWithTheWrongTokenDeliversNothing() async throws {
        let server = HookServer.forTesting()
        server.requiredToken = "tok"
        let readings = ReadingBox()
        server.onStatusLine = { readings.record($0) }
        try server.start()
        defer { server.stop() }

        let (_, wrong) = try await postStatusLine(port: server.port, token: "wrong", body: rateLimitsBody)
        let (_, missing) = try await postStatusLine(port: server.port, token: nil, body: rateLimitsBody)

        XCTAssertEqual(wrong.statusCode, 200)
        XCTAssertEqual(missing.statusCode, 200)
        XCTAssertTrue(readings.all.isEmpty)
    }

    func testAStatusLineWithoutRateLimitsDeliversNothingButStillAnswers() async throws {
        let server = HookServer.forTesting()
        server.requiredToken = "tok"
        let readings = ReadingBox()
        server.onStatusLine = { readings.record($0) }
        try server.start()
        defer { server.stop() }

        let (_, noLimits) = try await postStatusLine(port: server.port, token: "tok", body: #"{"session_id":"c1"}"#)
        let (_, notJSON) = try await postStatusLine(port: server.port, token: "tok", body: "not json")

        XCTAssertEqual(noLimits.statusCode, 200)
        XCTAssertEqual(notJSON.statusCode, 200, "an unreadable report is logged, and the status line never waits on it")
        XCTAssertTrue(readings.all.isEmpty)
    }

    // MARK: Answering with context

    private func postTool(to server: HookServer, token: String?, body: String) async throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/hook")!)
        request.httpMethod = "POST"
        request.setValue("tool_finished", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue("L1", forHTTPHeaderField: "X-LinkC-Session")
        if let token { request.setValue(token, forHTTPHeaderField: "X-LinkC-Token") }
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return String(decoding: data, as: UTF8.self)
    }

    func testAnAnswerIsSentAsContextForTheEventThatAsked() async throws {
        let server = HookServer.forTesting()
        server.requiredToken = "tok"
        server.contextFor = { _ in "read \"é\" again\n" }
        try server.start()
        defer { server.stop() }

        for hook in ["PostToolUse", "PostToolUseFailure"] {
            let body = #"{"hook_event_name":"\#(hook)","tool_name":"Bash"}"#
            let answer = try await postTool(to: server, token: "tok", body: body)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(answer.utf8)) as? [String: [String: String]])
            XCTAssertEqual(json, ["hookSpecificOutput": ["hookEventName": hook, "additionalContext": "read \"é\" again\n"]])
        }
        let unauthenticated = try await postTool(to: server, token: "wrong", body: #"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#)
        XCTAssertEqual(unauthenticated, "{}", "a caller without the token learns nothing")
    }

    /// An Edit or Write hook repeats the whole file it changed, so its body is several times the file.
    func testAToolCallOnALargeFileIsHeard() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-status-line-cache-\(UUID().uuidString).json")
        let server = HookServer(port: 0, statusLineCacheURL: cacheURL)
        let box = EventBox()
        server.onEvent = { box.record($0) }
        try server.start()
        defer { server.stop() }

        let file = String(repeating: "x", count: 2 << 20)
        _ = try await postTool(to: server, token: nil, body: #"{"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/repo/a"},"tool_response":{"originalFile":"\#(file)"}}"#)
        XCTAssertEqual(box.all.first?.fileTouch, FileTouch(kind: .edit, path: "/repo/a"))
    }

    func testNothingToSayIsAnEmptyAnswer() async throws {
        let server = HookServer.forTesting()
        server.contextFor = { _ in nil }
        try server.start()
        defer { server.stop() }
        let answer = try await postTool(to: server, token: nil, body: #"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#)
        XCTAssertEqual(answer, "{}")
    }
}
