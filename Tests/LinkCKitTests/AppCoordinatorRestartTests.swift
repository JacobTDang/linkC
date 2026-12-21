import XCTest
import os
@testable import LinkCKit

/// Restarting a session's agent in place. The agents are a script that records each start and what it is typed.
@MainActor
final class AppCoordinatorRestartTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!
    private var coordinators: [AppCoordinator] = []
    private let sink = RecordingSink()

    private final class RecordingSink: NotificationSink, Sendable {
        private let posted = OSAllocatedUnfairLock<[String]>(initialState: [])
        var titles: [String] { posted.withLock { $0 } }
        func deliver(id: String, title: String, body: String) { posted.withLock { $0.append(title) } }
    }

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("project"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for coordinator in coordinators {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        coordinators = []
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var folder: String { ProjectPath.canonical(tempDir.appendingPathComponent("project").path) }
    private var script: URL { tempDir.appendingPathComponent("agent.sh") }
    private var userSettings: URL { tempDir.appendingPathComponent("user-settings.json") }

    /// One line per start in `starts-<session>`: the arguments. The launch id goes to `launch-<session>`.
    /// `onTerm` runs when the process is told to stop.
    private func writeAgent(onTerm: String = "exit 0") throws {
        try """
        #!/bin/sh
        trap '\(onTerm)' TERM
        stty -echo -icanon -icrnl 2>/dev/null
        printf '%s' "$LINKC_LAUNCH" > "\(tempDir.path)/launch-$LINKC_SESSION"
        printf '\\033[?2004h'
        echo "$*" >> "\(tempDir.path)/starts-$LINKC_SESSION"
        /bin/cat <&0 >> "\(tempDir.path)/typed-$LINKC_SESSION" &
        wait $!
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    private func makeCoordinator(
        conversations: OpenCodeConversationReader = .unavailable, gap: TimeInterval = 0
    ) throws -> AppCoordinator {
        if !FileManager.default.fileExists(atPath: script.path) { try writeAgent() }
        let agent = script.path
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(), hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: agent, settingsDir: tempDir.appendingPathComponent("settings"),
            userSettingsURL: userSettings, manifestDir: tempDir.appendingPathComponent("manifest"),
            agentPathResolver: { _ in agent }, modelSettings: { .seeded }, modelLists: TestModelLists.none,
            deliverySettle: 0, injectionGap: gap, turnEndQuietPeriod: 0, openCodeConversations: conversations,
            isWatching: { _ in false })
        coordinators.append(coordinator)
        return coordinator
    }

    private func poll(_ message: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<TestWait.polls {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message)
    }

    private func read(_ name: String, _ id: String) -> String {
        (try? String(contentsOf: tempDir.appendingPathComponent("\(name)-\(id)"), encoding: .utf8)) ?? ""
    }
    private func starts(_ id: String) -> [String] { read("starts", id).split(separator: "\n").map(String.init) }

    /// Waits for the `count`th start and for its terminal to take a paste.
    private func started(_ id: String, _ count: Int, _ coordinator: AppCoordinator) async throws {
        try await poll("start \(count) never came: \(starts(id))") { self.starts(id).count == count }
        try await poll("paste never came on") { coordinator.terminals.session(id: id)?.acceptsPaste == true }
    }

    /// A Claude session whose conversation `c1` has had a turn.
    private func claude(
        _ coordinator: AppCoordinator, conversation: String = "c1", model: String? = nil, effort: ReasoningEffort? = nil,
        worker: Bool = false
    ) async throws -> Session {
        let session = try coordinator.newSession(cwd: folder, model: model, effort: effort, select: false, asWorker: worker)
        try await started(session.id, 1, coordinator)
        coordinator.handle(event(.stop, session.id, conversation: conversation))
        return try XCTUnwrap(coordinator.store.session(id: session.id))
    }

    /// A restart whose old process is still on its way out.
    private func beginRestart(_ id: String, _ coordinator: AppCoordinator) async throws -> Task<Void, Error> {
        let restart = Task { try await coordinator.restart(sessionId: id) }
        while !coordinator.restarting.contains(id) { await Task.yield() }
        XCTAssertEqual(coordinator.terminals.session(id: id)?.isRunning, true)
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .starting)
        return restart
    }

    private func event(_ kind: HookEventKind, _ id: String, conversation: String = "c1", launch: String? = nil,
                       transcript: String? = nil) -> HookEvent {
        HookEvent(kind: kind, linkcSessionId: id, claudeSessionId: conversation, cwd: folder, transcriptPath: transcript,
                  launchId: launch ?? read("launch", id))
    }

    private func entry(_ id: String) -> RestorableSession? {
        WorkspaceManifest(directory: tempDir.appendingPathComponent("manifest")).entries.first { $0.linkcId == id }
    }

    private func assertRefused(_ coordinator: AppCoordinator, _ id: String, _ words: String, line: UInt = #line) async {
        let before = coordinator.terminals.session(id: id)
        do {
            try await coordinator.restart(sessionId: id)
            XCTFail("it restarted", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(words), error.localizedDescription, line: line)
        }
        XCTAssertTrue(coordinator.terminals.session(id: id) === before, "the terminal was replaced", line: line)
        XCTAssertEqual(before?.isRunning, true, "the running agent was stopped", line: line)
    }

    // MARK: - What stays

    func testTheSessionKeepsItsPlaceAndConversationAndGetsANewProcess() async throws {
        let coordinator = try makeCoordinator()
        let first = try await claude(coordinator, conversation: "other")
        let session = try await claude(coordinator, model: "opus", effort: .high)
        let last = try await claude(coordinator, conversation: "third")
        coordinator.terminals.select(session.id)
        let old = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        let notified = sink.titles
        var changes: [SessionChange] = []
        coordinator.store.onChange = { changed, change in if changed.id == session.id { changes.append(change) } }

        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)

        let order = [first.id, session.id, last.id]
        XCTAssertEqual(coordinator.store.sessions.map(\.id), order)
        XCTAssertEqual(coordinator.terminals.sessions.map(\.id), order)
        XCTAssertEqual(coordinator.terminals.selectedId, session.id)
        let fresh = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        XCTAssertFalse(fresh === old)
        XCTAssertFalse(old.isRunning)
        XCTAssertNotEqual(fresh.processId, old.processId)
        let kept = try XCTUnwrap(coordinator.store.session(id: session.id))
        XCTAssertEqual(kept.title, session.title)
        XCTAssertEqual(kept.claudeSessionId, "c1")
        XCTAssertEqual(kept.model, "opus")
        XCTAssertEqual(kept.effort, .high)
        XCTAssertEqual(changes, [.state(from: .finished)], "it neither ended nor was opened again")
        XCTAssertTrue(starts(session.id)[1].hasPrefix("--resume c1 "), starts(session.id)[1])
        XCTAssertTrue(starts(session.id)[1].hasSuffix("--model opus --effort high"), starts(session.id)[1])
        let manifest = WorkspaceManifest(directory: tempDir.appendingPathComponent("manifest")).entries
        XCTAssertEqual(manifest.map(\.linkcId), order)
        XCTAssertEqual(manifest[1].claudeSessionId, "c1")
        XCTAssertTrue(manifest[1].wasActiveOnQuit)
        XCTAssertTrue(coordinator.restorables.isEmpty)
        XCTAssertEqual(sink.titles, notified)

        coordinator.handle(event(.sessionStart, session.id))
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .ready, "the new process's hooks reach it")
        XCTAssertEqual(coordinator.restartState(of: session.id), .available)
    }

    func testTheSettingsAreComposedAgain() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        try Data(#"{"env":{"NEW":"1"}}"#.utf8).write(to: userSettings)

        try await coordinator.restart(sessionId: session.id)

        let composed = try String(contentsOf: tempDir.appendingPathComponent("settings/session-\(session.id).json"), encoding: .utf8)
        XCTAssertTrue(composed.contains("\"NEW\""), composed)
    }

    // MARK: - The old process's end

    func testTheOldProcessesEndIsNotTheSessionsInEitherOrder() async throws {
        try writeAgent(onTerm: "sleep 0.2; exit 0")
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator, worker: true)
        let oldLaunch = read("launch", session.id)

        let restart = try await beginRestart(session.id, coordinator)
        coordinator.handle(event(.sessionEnd, session.id, launch: oldLaunch))
        XCTAssertNotNil(coordinator.store.session(id: session.id), "its SessionEnd before its exit")
        try await restart.value
        try await started(session.id, 2, coordinator)

        coordinator.handle(event(.sessionEnd, session.id, launch: oldLaunch))
        let kept = try XCTUnwrap(coordinator.store.session(id: session.id), "its SessionEnd after its exit")
        XCTAssertTrue(kept.isWorker)
        XCTAssertNil(entry(session.id)?.endedAt)
        XCTAssertNotNil(entry(session.id))

        coordinator.handle(event(.sessionEnd, session.id))
        XCTAssertNil(coordinator.store.session(id: session.id), "the new process's end is the session's")
    }

    func testTheNewProcessExitingEndsTheSession() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)

        coordinator.terminals.session(id: session.id)?.terminate()

        try await poll("the session outlived its process") { coordinator.store.session(id: session.id) == nil }
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), [session.id])
    }

    func testClosingTheSessionWhileItRestartsBringsNothingBack() async throws {
        try writeAgent(onTerm: "sleep 0.2; exit 0")
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        let restart = try await beginRestart(session.id, coordinator)

        coordinator.stopSession(session.id)
        try await restart.value

        XCTAssertNil(coordinator.store.session(id: session.id))
        XCTAssertNil(coordinator.terminals.session(id: session.id))
        XCTAssertEqual(starts(session.id).count, 1)
        XCTAssertTrue(coordinator.restarting.isEmpty)
    }

    // MARK: - Tasks and messages

    func testAMessageQueuedDuringTheRestartIsDeliveredOnceItIsIdle() async throws {
        try writeAgent(onTerm: "sleep 0.2; exit 0")
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        let inbox = InboxStore(workspaceRoot: folder)
        let restart = try await beginRestart(session.id, coordinator)
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .command, toSessionId: session.id, body: "hello again")
        coordinator.sampleAgentStates()
        XCTAssertEqual(try inbox.fetchPending().count, 1, "nothing is typed into the process on its way out")
        try await restart.value
        try await started(session.id, 2, coordinator)

        coordinator.handle(event(.sessionStart, session.id))

        try await poll("it was never typed") { self.read("typed", session.id).contains("hello again") }
        XCTAssertEqual(try inbox.fetchPending().count, 0)
    }

    func testATaskCutOffStaysWithTheSessionWhichIsAskedToCarryOn() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator, worker: true)
        let inbox = InboxStore(workspaceRoot: folder)
        let task = try inbox.createTask(from: .codex, to: .claude, prompt: "build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        coordinator.handle(event(.userPromptSubmit, session.id))
        await assertRefused(coordinator, session.id, "its turn is still running")

        try await coordinator.restart(sessionId: session.id, interrupting: true)
        try await started(session.id, 2, coordinator)
        coordinator.sampleAgentStates()

        let kept = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(kept.state, .delivered)
        XCTAssertEqual(kept.assigneeSessionId, session.id)
        coordinator.handle(event(.sessionStart, session.id))
        try await poll("it was never asked") { self.read("typed", session.id).contains("Carry on with task \(task.id)") }
    }

    func testAnIdleSessionIsNotAskedToCarryOn() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        let inbox = InboxStore(workspaceRoot: folder)
        let task = try inbox.createTask(from: .codex, to: .claude, prompt: "build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)

        try await coordinator.restart(sessionId: session.id)

        XCTAssertFalse(try inbox.fetchPending().contains { $0.toSessionId == session.id })
    }

    // MARK: - State

    func testOnlyWhatDescribedTheOldProcessIsReset() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        let id = session.id
        coordinator.recordInjection(sessionId: id, text: "a brief")
        coordinator.sampleAgentStates()
        XCTAssertNotNil(coordinator.screenUnchangedSince(id))
        coordinator.remoteControl.lastUserInput[id] = Date()
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "proj", startedAt: Date(), baseline: .nothing)
        coordinator.limitSignatures[id] = "x"
        coordinator.limitHeldModelTasks[id] = "T1"
        coordinator.openingPrompts[id] = OpeningPrompt(text: "later", since: Date())
        coordinator.sessionStatuses.accept(sessionId: id, body: Data(#"{"model":{"id":"m1"}}"#.utf8))

        try await coordinator.restart(sessionId: id)

        XCTAssertNil(coordinator.screenUnchangedSince(id))
        XCTAssertNil(coordinator.lastInjectionAt[id])
        XCTAssertNil(coordinator.remoteControl.lastUserInput[id])
        XCTAssertEqual(coordinator.remoteControl.runs[id]?.outcome, .failed(RemoteControl.sessionRestarted))
        XCTAssertNil(coordinator.limitSignatures[id])
        XCTAssertNil(coordinator.sessionStatuses.status(for: id))
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: id), ["a brief"], "the conversation still shows it")
        XCTAssertEqual(coordinator.limitHeldModelTasks[id], "T1")
        XCTAssertEqual(coordinator.openingPrompts[id]?.text, "later")
    }

    private static let codexWorking = ["• Working (3s • esc to interrupt)", "", "› "]

    private func show(_ rows: [String], in session: Session, _ coordinator: AppCoordinator) throws {
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        terminal.terminalView.feed(text: "\u{1b}[2J\u{1b}[H" + rows.joined(separator: "\r\n"))
    }

    /// Text linkC submits is said in the conversation; a slash command is not.
    func testWhatLinkCSubmitsCountsAsSaid() async throws {
        let coordinator = try makeCoordinator()
        let session = try coordinator.newSession(cwd: folder, agent: .codex, select: false)
        coordinator.recordInjection(sessionId: session.id, text: "/model gpt-x", startsWork: true)
        XCTAssertEqual(coordinator.store.session(id: session.id)?.folderConversation, .unspoken)
        coordinator.recordInjection(sessionId: session.id, text: "build it", startsWork: true)
        XCTAssertEqual(coordinator.store.session(id: session.id)?.folderConversation, .newest)
    }

    /// The agent draws its conversation again, an old limit banner with it. Only one printed after that is news.
    func testALimitBannerDrawnAgainIsNotANewLimit() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator, worker: true)
        let inbox = InboxStore(workspaceRoot: folder)
        let banner = "Claude usage limit reached. Your limit will reset at 3pm."
        XCTAssertNotNil(LimitDetector.detectLimit(inOutput: banner, agent: .claude))
        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)
        try show([banner, "", "❯ "], in: session, coordinator)
        coordinator.handle(event(.sessionStart, session.id))
        coordinator.sampleAgentStates()
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude, model: nil))

        coordinator.handle(event(.userPromptSubmit, session.id))
        try show([banner, "", "❯ go on", "", "⏺ on it"], in: session, coordinator)
        coordinator.sampleAgentStates()
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude, model: nil), "the old banner is still on screen")

        try show([banner, "", "❯ go on", "", banner], in: session, coordinator)
        coordinator.sampleAgentStates()
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude, model: nil), "a second one is new")
    }

    /// The file notices keep what the conversation read, though the old process says it ended.
    func testWhatTheConversationReadIsStillKnownAfterTheOldProcessesEnd() async throws {
        let coordinator = try makeCoordinator()
        try coordinator.start()
        let session = try await claude(coordinator)
        let other = try await claude(coordinator, conversation: "c2")
        let oldLaunch = read("launch", session.id)
        let file = #""tool_input":{"file_path":"\#(folder)/a.txt"},"cwd":"\#(folder)""#
        _ = try await post(coordinator, session.id, "tool_finished", oldLaunch,
                           #"{"hook_event_name":"PostToolUse","tool_name":"Read",\#(file)}"#)

        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)
        _ = try await post(coordinator, session.id, "session_end", oldLaunch, "{}")
        _ = try await post(coordinator, other.id, "tool_finished", read("launch", other.id),
                           #"{"hook_event_name":"PostToolUse","tool_name":"Edit",\#(file)}"#)
        let answer = try await post(coordinator, session.id, "user_prompt_submit", read("launch", session.id),
                                    #"{"hook_event_name":"UserPromptSubmit","cwd":"\#(folder)"}"#)

        XCTAssertTrue(answer.contains("a.txt"), answer)
    }

    /// Sends a hook as a session's process does, and returns linkC's answer.
    private func post(_ coordinator: AppCoordinator, _ id: String, _ event: String, _ launch: String, _ body: String) async throws -> String {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(coordinator.hookPort)/hook")))
        request.httpMethod = "POST"
        for (name, value) in ["X-LinkC-Event": event, "X-LinkC-Session": id, "X-LinkC-Launch": launch,
                              "X-LinkC-Token": coordinator.hookToken] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = Data(body.utf8)
        return String(decoding: try await URLSession.shared.data(for: request).0, as: UTF8.self)
    }

    /// Restarting takes a limited worker out of `.error`; that is not the limit's end.
    func testALimitedWorkerIsNotToldItsLimitEndedByARestart() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator, worker: true)
        let inbox = InboxStore(workspaceRoot: folder)
        let task = try inbox.createTask(from: .codex, to: .claude, prompt: "build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.recordLimit(agent: .claude, reason: "limit", cooldown: 3600, pool: nil)
        coordinator.limitHeldModelTasks[session.id] = task.id
        coordinator.store.updateState(id: session.id, to: .error)

        try await coordinator.restart(sessionId: session.id)
        coordinator.resumeModelTaskAfterLimit(of: session.id)

        XCTAssertFalse(try inbox.fetchPending().contains { $0.toSessionId == session.id })
        XCTAssertEqual(coordinator.limitHeldModelTasks[session.id], task.id)
    }

    // MARK: - Refused, with the running agent left alone

    func testAClaudeConversationNeverWrittenIsNotRestarted() async throws {
        let coordinator = try makeCoordinator()
        let session = try coordinator.newSession(cwd: folder, select: false)
        try await started(session.id, 1, coordinator)
        await assertRefused(coordinator, session.id, "conversation's id")
        let transcript = tempDir.appendingPathComponent("c1.jsonl")
        coordinator.handle(event(.sessionStart, session.id, transcript: transcript.path))
        await assertRefused(coordinator, session.id, "nothing has been said")

        try Data("{}\n".utf8).write(to: transcript)

        XCTAssertEqual(coordinator.restartState(of: session.id), .available)
    }

    func testSettingsThatCannotBeComposedLeaveTheAgentRunning() async throws {
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)
        try Data("{ not json".utf8).write(to: userSettings)

        await assertRefused(coordinator, session.id, "user settings")
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .finished)
        coordinator.handle(event(.userPromptSubmit, session.id))
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .working, "its hooks still count")
    }

    func testCodexContinuesItsFoldersConversationOnItsModel() async throws {
        let coordinator = try makeCoordinator()
        let session = try coordinator.newSession(cwd: folder, agent: .codex, model: "gpt-x", effort: .high, select: false)
        try await started(session.id, 1, coordinator)
        await assertRefused(coordinator, session.id, "nothing has been said")
        // Codex shows a turn's status row while its tool servers start.
        try show(Self.codexWorking, in: session, coordinator)
        coordinator.sampleAgentStates()
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .working)
        coordinator.store.updateState(id: session.id, to: .finished)
        await assertRefused(coordinator, session.id, "nothing has been said")
        coordinator.terminals.session(id: session.id)?.onUserInput?()
        coordinator.sampleAgentStates()
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .working)
        coordinator.store.updateState(id: session.id, to: .finished)

        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)

        // Codex drops every `-c` before a subcommand that has one of its own, linkC's session id among them.
        let options = try XCTUnwrap(starts(session.id)[1].range(of: #"--model gpt-x -c model_reasoning_effort="high" resume --last"#))
        XCTAssertEqual(options.upperBound, starts(session.id)[1].endIndex, starts(session.id)[1])
        XCTAssertEqual(coordinator.store.session(id: session.id)?.model, "gpt-x")
        XCTAssertEqual(coordinator.store.session(id: session.id)?.folderConversation, .newest)

        let other = try coordinator.newSession(cwd: folder, agent: .codex, select: false)
        await assertRefused(coordinator, session.id, "is open in this folder")
        coordinator.stopSession(other.id)
        await assertRefused(coordinator, session.id, "was open in this folder")
    }

    /// OpenCode would open a new conversation in place of one it has not saved, or one on a model linkC does not run.
    func testAnOpenCodeConversationIsReopenedOrLeftRunning() async throws {
        let model = OSAllocatedUnfairLock<String?>(initialState: nil)
        let coordinator = try makeCoordinator(conversations: OpenCodeConversationReader(
            model: { _, _ in model.withLock { $0 } }, conversations: { _ in [] }))
        let session = try coordinator.newSession(cwd: folder, agent: .opencode, select: false)
        try await started(session.id, 1, coordinator)
        await assertRefused(coordinator, session.id, "conversation's id")
        coordinator.store.bindConversation("ses_1", toSession: session.id)
        await assertRefused(coordinator, session.id, "not saved")
        model.withLock { $0 = "openai/gpt-paid" }
        await assertRefused(coordinator, session.id, "not free")

        let free = try XCTUnwrap(session.model)
        model.withLock { $0 = free }
        try await coordinator.restart(sessionId: session.id)
        try await started(session.id, 2, coordinator)

        XCTAssertTrue(starts(session.id)[1].contains("--session ses_1"), starts(session.id)[1])
        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "ses_1")
    }

    // MARK: - A relaunch that throws

    func testARelaunchThatThrowsEndsTheSessionLoudly() async throws {
        // The program goes away while the old process is stopping, after every check has passed.
        try writeAgent(onTerm: "rm -f \"$0\"; exit 0")
        let coordinator = try makeCoordinator()
        let session = try await claude(coordinator)

        do {
            try await coordinator.restart(sessionId: session.id)
            XCTFail("nothing was thrown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("missing or not executable"), error.localizedDescription)
        }

        XCTAssertNil(coordinator.store.session(id: session.id))
        XCTAssertNil(coordinator.terminals.session(id: session.id))
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), [session.id], "it can be restored by hand")
        XCTAssertTrue(coordinator.restarting.isEmpty)
    }
}
