import XCTest
@testable import LinkCKit

/// Which of the CLI's permission prompts linkC may answer for you in a project where you asked it to.
final class PermissionPromptTests: XCTestCase {
    private func prompt(_ tool: String, _ command: String? = nil, mode: String? = "bypassPermissions") -> PermissionPrompt {
        PermissionPrompt(toolName: tool, command: command, mode: mode)
    }

    func testAnOrdinaryPromptCanBeAnswered() {
        for command in [
            "ls -la", "f=$(grep -l x a/*b*.json | tail -1); id=${${f:t}%.json}; tools/wait $id --max 590; echo \"exit $?\"",
            "docker run --rm image", "grep -rn confirm src", "cat farm/rm-notes.txt", "npm run format", "./scripts/rm.sh --help",
            "git commit -m 'cleaner'", "clean=1 make", "git status; make clean", "python3 -c 'd = {}; del d[1]'",
        ] {
            XCTAssertNil(prompt("Bash", command).keepsForUser, command)
        }
        for tool in ["Edit", "Write", "Read", "WebFetch", "mcp__server__tool"] { XCTAssertNil(prompt(tool).keepsForUser, tool) }
        XCTAssertNil(prompt("Bash", "ls", mode: nil).keepsForUser, "not every event names the mode")
        XCTAssertNil(prompt("Edit", mode: "default").keepsForUser)
    }

    /// The prompts left where all others are skipped guard against a removal gone wrong: that is yours to read.
    func testACommandThatDeletesIsAlwaysYours() {
        for command in [
            "rm -rf build", "/bin/rm x", "\\rm x", "cd a && rm -f \"$TMP\"/*", "echo hi\nrm -r x", "x=$(rm -rf ~)", "(rm x)", "`rm x`",
            "'rm' x", "r''m -rf ~", "rmdir old", "find . -name '*.tmp' -delete", "unlink a", "shred -u key", "git clean -fdx",
            "git -C repo clean -fd", "python3 -c 'import shutil; shutil.rmtree(\"x\")'", "npx rimraf dist", "sudo rm x", "true;rm x",
            "find . | xargs rm", "RM=1 rm x", "srm x", "git -C \"/a/My Project\" clean -fdx", "git -c 'core.x=a b' clean -fd",
            "git worktree remove --force ../old", "rsync -a --delete empty/ target/", "rsync -a --delete-after a/ b/",
            "printf 'cd x\\nrm -rf y\\n' | sh", "bash -c $'cd x\\nrm -rf y'",
            "python3 -c 'import os; os.remove(\"x\")'", "python3 -c 'import os; os.unlink(\"x\")'", "python3 -c 'Path(\"x\").unlink()'",
            "node -e 'fs.rmSync(\"dist\", {recursive: true})'", "node -e 'fs.unlinkSync(\"a\")'", "ruby -e 'FileUtils.rm_rf(\"x\")'",
        ] {
            XCTAssertEqual(prompt("Bash", command).keepsForUser, .deletes, command)
        }
        XCTAssertEqual(prompt("Bash", nil).keepsForUser, .unreadable, "a command linkC cannot see is not one it can vouch for")
        XCTAssertEqual(prompt("Bash", "").keepsForUser, .unreadable)
        for command in ["Remove-Item x", "del x", "ri -Recurse x", "rd /s /q x"] {
            XCTAssertEqual(prompt("PowerShell", command).keepsForUser, .deletes, command)
        }
        XCTAssertEqual(prompt("ExitWorktree").keepsForUser, .deletes)
    }

    func testAnMCPToolThatDeletesIsAlwaysYours() {
        for tool in ["mcp__github__delete_file", "mcp__drive__trash_file", "mcp__list__removeItem"] {
            XCTAssertEqual(prompt(tool).keepsForUser, .deletes, tool)
        }
        XCTAssertEqual(prompt("mcp__pc__PowerShell", "Remove-Item -Recurse x").keepsForUser, .deletes)
        XCTAssertEqual(prompt("mcp__pc__PowerShell", "del x").keepsForUser, .deletes)
        XCTAssertEqual(prompt("mcp__pc__FileSystem", "x\ndelete").keepsForUser, .deletes)
        XCTAssertNil(prompt("mcp__pc__PowerShell", "Get-ChildItem x").keepsForUser)
        XCTAssertNil(prompt("mcp__chat__send", "please delete the draft").keepsForUser, "a mention is not a setting")
    }

    func testQuestionsAndPlansAreAlwaysYours() {
        XCTAssertEqual(prompt("AskUserQuestion").keepsForUser, .decision)
        XCTAssertEqual(prompt("ExitPlanMode").keepsForUser, .decision)
        XCTAssertEqual(prompt("Edit", mode: "plan").keepsForUser, .planning)
        XCTAssertEqual(prompt("Bash", "ls", mode: "plan").keepsForUser, .planning)
    }

    func testItIsReadFromTheEvent() throws {
        func decode(_ body: String) throws -> HookEvent {
            try XCTUnwrap(HookEventDecoder.decode(
                headers: ["X-LinkC-Event": "permission_request", "X-LinkC-Session": "L1"], body: Data(body.utf8)))
        }
        let event = try decode(#"{"hook_event_name":"PermissionRequest","permission_mode":"bypassPermissions","tool_name":"Bash","tool_input":{"command":"ls","description":"List"},"agent_id":"a1"}"#)
        XCTAssertEqual(event.permission, prompt("Bash", "ls"))
        XCTAssertEqual(event.agentId, "a1")

        let edit = try decode(#"{"hook_event_name":"PermissionRequest","permission_mode":"default","tool_name":"Edit","tool_input":{"file_path":"/a","command":7}}"#)
        XCTAssertEqual(edit.permission, prompt("Edit", mode: "default"))

        let server = try decode(#"{"hook_event_name":"PermissionRequest","tool_name":"mcp__pc__run","tool_input":{"steps":[{"mode":"delete"},7]}}"#)
        XCTAssertEqual(server.permission, prompt("mcp__pc__run", "delete", mode: nil))

        for body in ["", "[]", #"{"hook_event_name":"PermissionRequest"}"#, #"{"hook_event_name":"PostToolUse","tool_name":"Bash"}"#] {
            let unread = try decode(body)
            XCTAssertNil(unread.permission, body)
            XCTAssertNotNil(unread.unreadable, body)
        }
    }
}

/// A project where permission prompts are accepted: which sessions it covers, and what the CLI is told.
@MainActor
final class AutoAcceptTests: XCTestCase {
    nonisolated(unsafe) private var home: URL!
    private var coordinator: AppCoordinator!
    private var accepted: Set<String> = []

    private struct SilentSink: NotificationSink {
        func deliver(id: String, title: String, body: String) {}
    }

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-accept-\(UUID().uuidString)")
        for folder in ["yes", "no"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let script = home.appendingPathComponent("claude.sh")
        try "#!/bin/sh\nexec /bin/cat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        coordinator = AppCoordinator(
            terminals: TerminalSessionManager(), hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: SilentSink(), now: { Date() }),
            claudePath: script.path, settingsDir: home.appendingPathComponent("settings"),
            userSettingsURL: home.appendingPathComponent("user-settings.json"),
            manifestDir: home.appendingPathComponent("manifest"), userHome: home, modelSettings: { .seeded },
            modelLists: TestModelLists.none, isWatching: { _ in false })
        accepted = [ProjectPath.canonical(home.appendingPathComponent("yes").path)]
        coordinator.acceptsPermissions = { [unowned self] in accepted.contains(ProjectPath.canonical($0.cwd)) }
    }

    override func tearDown() async throws {
        coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
        coordinator.shutdown()
        coordinator = nil
        try? FileManager.default.removeItem(at: home)
    }

    private func event(_ session: String?, _ command: String = "ls", tool: String = "Bash", mode: String = "bypassPermissions",
                       cwd: String? = nil, launch: String? = nil) -> HookEvent {
        HookEvent(kind: .permissionRequest, linkcSessionId: session, claudeSessionId: "c1", cwd: cwd,
                  permission: PermissionPrompt(toolName: tool, command: command, mode: mode), launchId: launch)
    }

    private func expect(_ accepted: Bool, _ event: HookEvent, _ message: String = "", line: UInt = #line) async {
        let got = await coordinator.acceptsPermission(event)
        XCTAssertEqual(got, accepted, message, line: line)
    }

    func testOnlyTheProjectsSessionsAreAnswered() async throws {
        let yes = try coordinator.newSession(cwd: home.appendingPathComponent("yes").path, select: false).id
        let no = try coordinator.newSession(cwd: home.appendingPathComponent("no").path, select: false).id
        await expect(true, event(yes))
        await expect(false, event(yes, "rm -rf x"))
        await expect(false, event(no))
        await expect(false, event(nil))
        await expect(false, event("gone"))
        await expect(false, event(yes, launch: "a process that was replaced"))
        await expect(false, HookEvent(kind: .permissionRequest, linkcSessionId: yes, claudeSessionId: "c1", cwd: nil),
                     "an event linkC could not read is not answered")

        // It is asked each time, so turning it off holds from the next prompt on.
        accepted = []
        await expect(false, event(yes))
    }

    /// The project sits in a temporary folder here, so what is outside both is somewhere else on the disk.
    func testADeleteIsAnsweredWhenEveryPathIsSureAndTheProjects() async throws {
        let folder = home.appendingPathComponent("yes").path
        let yes = try coordinator.newSession(cwd: folder, select: false).id
        let no = try coordinator.newSession(cwd: home.appendingPathComponent("no").path, select: false).id
        await expect(true, event(yes, "rm -rf x", cwd: folder))
        await expect(true, event(yes, "F=\(folder)/x; rm -rf $F/a $F/*.sh"))
        await expect(false, event(no, "rm -rf x", cwd: folder), "its project is off")
        await expect(false, event(yes, "rm -rf $F/a", cwd: folder))
        await expect(false, event(yes, "rm -rf /opt/x", cwd: folder))
        await expect(false, event(yes, "rm -rf x", cwd: "/opt"))
        await expect(false, event(yes, "rm -rf x", tool: "PowerShell", cwd: folder))
        await expect(false, event(yes, "rm -rf x", mode: "plan", cwd: folder))
    }

    private func answer(port: UInt16, session: String, command: String, token: String) async throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hook")!)
        request.httpMethod = "POST"
        request.setValue("permission_request", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue(session, forHTTPHeaderField: "X-LinkC-Session")
        request.setValue(token, forHTTPHeaderField: "X-LinkC-Token")
        request.httpBody = Data(#"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"\#(command)"}}"#.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return String(decoding: data, as: UTF8.self)
    }

    /// End to end through the coordinator's own server, as the CLI asks it.
    func testARunningCoordinatorAnswersForTheProjectAlone() async throws {
        try coordinator.start()
        for name in ["yes", "no"] {
            _ = coordinator.store.create(cwd: home.appendingPathComponent(name).path, title: name, id: name)
        }
        let port = coordinator.hookPort, token = coordinator.hookToken
        let yes = try await answer(port: port, session: "yes", command: "ls", token: token)
        XCTAssertTrue(yes.contains(#""behavior":"allow""#), yes)
        for (session, command, token) in [("no", "ls", token), ("yes", "rm -rf x", token), ("gone", "ls", token), ("yes", "ls", "wrong")] {
            let nothing = try await answer(port: port, session: session, command: command, token: token)
            XCTAssertEqual(nothing, "{}", "\(session): \(command)")
        }
    }

    /// With real git, decided as the app decides it: the project "yes" is on, and each prompt comes from a session
    /// elsewhere on disk.
    func testARunningCoordinatorAnswersForTheProjectsWorktrees() async throws {
        let yes = home.appendingPathComponent("yes")
        try runGit(["init", "-q", "-b", "main"], in: yes)
        try runGit(["commit", "-q", "--allow-empty", "-m", "start"], in: yes)
        try runGit(["worktree", "add", "-q", "-b", "fix", ".worktrees/fix"], in: yes)
        try runGit(["worktree", "add", "-q", "-b", "far", home.appendingPathComponent("far").path], in: yes)
        let other = yes.appendingPathComponent(".worktrees/other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try runGit(["init", "-q"], in: other)
        let folders = ["yes": yes, "fix": yes.appendingPathComponent(".worktrees/fix"), "far": home.appendingPathComponent("far"), "other": other]
        for (name, folder) in folders { _ = coordinator.store.create(cwd: folder.path, title: name, id: name) }

        let roots = RepoRoots()
        coordinator.acceptsPermissions = { [unowned self] session in
            AutoAccept.covers(session, listedIn: session.cwd, root: roots.roots[session.cwd]) { accepted.contains($0) }
        }
        try coordinator.start()
        let port = coordinator.hookPort, token = coordinator.hookToken
        func isAccepted(_ session: String, _ command: String = "ls") async throws -> Bool {
            try await answer(port: port, session: session, command: command, token: token).contains(#""behavior":"allow""#)
        }
        for (session, expected) in [("yes", true), ("fix", false), ("far", false), ("other", false)] {
            let got = try await isAccepted(session)
            XCTAssertEqual(got, expected, "\(session), before git has answered")
        }

        await roots.resolve(coordinator.store.sessions.map(\.cwd))

        for (session, expected) in [("yes", true), ("fix", true), ("far", true), ("other", false)] {
            let got = try await isAccepted(session)
            XCTAssertEqual(got, expected, session)
        }
        let deletes = try await isAccepted("fix", "rm -rf x")
        XCTAssertFalse(deletes, "deleting stays yours in a worktree too")
        accepted = []
        let off = try await isAccepted("fix")
        XCTAssertFalse(off)
    }

    /// Where a session may move without being asked: a folder of a project that is on, or a worktree git made of one.
    func testTheFoldersAProjectCovers() throws {
        let yes = home.appendingPathComponent("yes"), far = home.appendingPathComponent("far")
        try runGit(["init", "-q", "-b", "main"], in: yes)
        try runGit(["commit", "-q", "--allow-empty", "-m", "start"], in: yes)
        try runGit(["worktree", "add", "-q", "-b", "far", far.path], in: yes)
        let nested = yes.appendingPathComponent("vendor/other"), claims = home.appendingPathComponent("no")
        for folder in [nested, yes.appendingPathComponent("src/deep"), far.appendingPathComponent("src")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try runGit(["init", "-q"], in: nested)
        // It says it is a worktree of the project, and git never made it.
        try FileManager.default.copyItem(at: far.appendingPathComponent(".git"), to: claims.appendingPathComponent(".git"))
        try FileManager.default.createSymbolicLink(at: yes.appendingPathComponent("away"), withDestinationURL: claims)

        func isCovered(_ path: String) -> Bool {
            AutoAccept.covers(folder: home.appendingPathComponent(path).path) { accepted.contains(ProjectPath.canonical($0)) }
        }
        for path in ["yes", "yes/src/deep", "far", "far/src"] { XCTAssertTrue(isCovered(path), path) }
        for path in ["", "no", "yes/vendor/other", "yes/away", "yes-too"] { XCTAssertFalse(isCovered(path), path) }
        accepted = []
        for path in ["yes", "far"] { XCTAssertFalse(isCovered(path), path) }
    }

    func testTheCLIIsToldYesOrNothing() async throws {
        let server = HookServer.forTesting()
        server.requiredToken = "tok"
        server.acceptsPermission = { $0.permission?.command == "ls" }
        let heard = Heard()
        server.onEvent = { _ in heard.add() }
        try server.start()
        defer { server.stop() }

        func answer(_ command: String, token: String = "tok") async throws -> String {
            try await self.answer(port: server.port, session: "L1", command: command, token: token)
        }
        let accepted = try await answer("ls")
        let yes = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(accepted.utf8)) as? NSDictionary)
        XCTAssertEqual(yes, ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]]])
        let other = try await answer("make")
        XCTAssertEqual(other, "{}", "the CLI asks you as it would without linkC")
        let stranger = try await answer("ls", token: "wrong")
        XCTAssertEqual(stranger, "{}")
        XCTAssertEqual(heard.count, 0, "a prompt changes no session's state by itself")
    }

    func testSessionsAskLinkCFirst() throws {
        let hooks = SettingsComposer.linkcHooks(port: 9, token: "tok-test")
        let blocks = try XCTUnwrap(hooks["PermissionRequest"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 1)
        XCTAssertNil(blocks[0]["matcher"])
        let hook = try XCTUnwrap((blocks[0]["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(hook["type"] as? String, "http")
        XCTAssertEqual((hook["headers"] as? [String: String])?["X-LinkC-Event"], "permission_request")
        // linkC answers at once; a linkC that hangs must not hold a prompt back for the default ten minutes.
        XCTAssertEqual(hook["timeout"] as? Int, 5)
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var heard = 0
        var count: Int { lock.withLock { heard } }
        func add() { lock.withLock { heard += 1 } }
    }
}
