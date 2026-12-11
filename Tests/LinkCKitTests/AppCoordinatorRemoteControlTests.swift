import XCTest
import os
@testable import LinkCKit

private final class RemoteControlTestClock: Sendable {
    private let box: OSAllocatedUnfairLock<Date>
    /// Starts a little after now: a terminal's paste-ready time is the real clock's, and a session counts as
    /// settled only once the coordinator's clock is past it. Not far after, or linkC would take an answer written
    /// in real time for one nobody collected.
    init() { box = OSAllocatedUnfairLock(initialState: Date().addingTimeInterval(30)) }
    func advance(_ seconds: TimeInterval) { box.withLock { $0 = $0.addingTimeInterval(seconds) } }
    func now() -> Date { box.withLock { $0 } }
}

private final class RemoteControlNoticeSink: NotificationSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _deliveries: [(title: String, body: String)] = []
    var deliveries: [(title: String, body: String)] {
        lock.lock(); defer { lock.unlock() }; return _deliveries
    }
    func deliver(id: String, title: String, body: String) {
        lock.lock(); _deliveries.append((title, body)); lock.unlock()
    }
}

/// Turning Remote Control on in the sessions linkC runs: a request from `linkc_remote_control`, each session typed
/// into once it is idle, the dialog answered from what its screen shows, and the answer written back. The agent
/// CLI is a stand-in that records every byte typed to it; the screen it would draw is drawn by the test.
@MainActor
final class AppCoordinatorRemoteControlTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!
    /// Made as each test starts, not when XCTest makes the test objects: those are all made before the first test
    /// runs, so in a slow suite a clock made then is behind the real clock by the time a late test reads it.
    nonisolated(unsafe) private var clock: RemoteControlTestClock!
    private let sink = RemoteControlNoticeSink()

    override func setUpWithError() throws {
        clock = RemoteControlTestClock()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-rc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var requests: OpenRequestStore { OpenRequestStore(directory: tempDir.appendingPathComponent("remote-control-requests")) }
    private var folder: String { ProjectPath.canonical(tempDir.path) }
    private var projectName: String { URL(fileURLWithPath: folder).lastPathComponent }

    private func makeCoordinator() -> AppCoordinator {
        // Every agent's stand-in records the raw bytes typed to it, one file per session, and draws nothing.
        let agents = tempDir.appendingPathComponent("agents")
        try? FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let script = agents.appendingPathComponent("agent")
        try? """
            #!/bin/sh
            stty raw -echo 2>/dev/null
            printf '\\033[?2004h'
            exec /usr/bin/tee "\(tempDir.path)/input-$LINKC_SESSION" > /dev/null

            """.write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let settingsDir = tempDir.appendingPathComponent("settings")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let clock: RemoteControlTestClock = clock
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: script.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            agentPathResolver: { _ in script.path },
            modelSettings: { .seeded },
            modelLists: TestModelLists.none,
            deliverySettle: 0,
            injectionGap: 0,
            now: { clock.now() },
            remoteControlRequests: requests,
            isWatching: { _ in false }
        )
    }

    private func stopAll(_ coordinator: AppCoordinator) {
        coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
        coordinator.shutdown()
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async throws -> Bool {
        for _ in 0..<TestWait.polls {
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    /// A running session of `agent`, idle, on a stand-in that has negotiated paste.
    private func openSession(_ coordinator: AppCoordinator, agent: AgentKind = .claude, state: SessionState = .ready) async throws -> (Session, TerminalSession) {
        let session = try coordinator.newSession(cwd: folder, agent: agent, select: false)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        terminal.terminalView.getTerminal().resize(cols: 120, rows: 40)
        let negotiated = try await waitUntil { terminal.acceptsPaste }
        XCTAssertTrue(negotiated, "the stand-in never negotiated paste")
        coordinator.store.updateState(id: session.id, to: state)
        return (session, terminal)
    }

    private func draw(_ fixture: String, on terminal: TerminalSession) throws {
        terminal.terminalView.feed(text: try CodexScreenFixture.terminalInput("claude-remote-control-\(fixture)"))
    }

    private func drawIdle(on terminal: TerminalSession) {
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
    }

    /// Every byte the stand-in for `session` has been typed so far.
    private func typed(_ session: Session) -> String {
        (try? String(contentsOfFile: "\(tempDir.path)/input-\(session.id)", encoding: .utf8)) ?? ""
    }

    /// The reason line the failed fixture draws, as the agent CLI words it.
    private let subscriptionFailure = "Remote Control requires a claude.ai subscription. Run `claude auth login` to sign in with your claude.ai account."

    private func ask(createdAt: Date? = nil) throws -> OpenRequest {
        let request = OpenRequest(agent: .claude, folder: folder, prompt: nil, tier: nil, task: nil, createdAt: createdAt ?? clock.now())
        try requests.submit(request)
        return request
    }

    private func answer(to request: OpenRequest) throws -> OpenResult? {
        try requests.result(for: request.id)
    }

    // MARK: - The whole run

    /// The first run: idle, so the command is typed; the dialog comes up and is answered once it has been
    /// on screen a second; the footer then says active, and the answer goes back.
    func testAnIdleSessionIsTypedItsNameAnswersTheDialogAndConnects() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()

        coordinator.handleRemoteControl()

        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
        XCTAssertNil(try answer(to: request), "the session has not said anything yet")
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: session.id).contains(command),
                      "recorded, so linkC's own echo is not read as the agent's banner")

        try draw("dialog", on: terminal)
        coordinator.handleRemoteControl()
        clock.advance(0.5)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(typed(session), command + "\r", "the dialog has not been on screen for a second yet")
        clock.advance(1)
        coordinator.handleRemoteControl()
        let answered = try await waitUntil { typed(session) == command + "\r\r" }
        XCTAssertTrue(answered, "typed: \(typed(session).debugDescription)")

        try draw("connected", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): connected")
        XCTAssertTrue(coordinator.remoteControl.isEmpty)
        XCTAssertTrue(sink.deliveries.isEmpty, "nothing failed, so nobody is told")
        XCTAssertTrue(requests.pending().isEmpty)
    }

    /// With Never mind highlighted, the number selects Enable; Enter would have turned Remote Control down.
    func testTheDialogsAnswerFollowsTheHighlight() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand)

        try draw("dialog-never-mind-highlighted", on: terminal)
        coordinator.handleRemoteControl()
        clock.advance(1.5)
        coordinator.handleRemoteControl()

        let answered = try await waitUntil { typed(session) == command + "\r1" }
        XCTAssertTrue(answered, "typed: \(typed(session).debugDescription)")
    }

    func testASessionAlreadyConnectedGetsNothingTyped() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try draw("connected", on: terminal)
        let request = try ask()

        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): already connected")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "")
    }

    /// The footer's pill once its badge has worn out is a bare `/rc`, and a compact footer draws `rc` for every state.
    func testASessionWhoseFooterShowsABareRcIsAlreadyConnectedAndGetsNothingTyped() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try draw("connected-bare-pill", on: terminal)
        let request = try ask()

        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): already connected")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "")
    }

    /// Still connecting when the command is typed: the run waits for the connection, not for the dialog.
    func testAConnectingPillKeepsTheRunWatchingUntilItIsActive() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { !typed(session).isEmpty }
        XCTAssertTrue(typedCommand)

        try draw("connecting", on: terminal)
        clock.advance(10)
        coordinator.handleRemoteControl()
        XCTAssertNil(try answer(to: request), "still connecting")

        try draw("connected", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        XCTAssertEqual(try XCTUnwrap(try answer(to: request)).message, "1 Claude Code session is open in linkC.\n\(projectName): connected")
    }

    // MARK: - A session that was connected all along

    /// A compact footer says nothing, so the command is typed and opens the panel: the main way a connected
    /// session is found. It is closed with Escape and nothing else, and reported as already connected.
    func testAConnectedSessionFoundThroughItsPanelIsClosedWithEscape() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")

        try draw("status-panel", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        let escaped = try await waitUntil { typed(session) == command + "\r\u{1b}" }
        XCTAssertTrue(escaped, "typed: \(typed(session).debugDescription)")
        XCTAssertNil(try answer(to: request), "the panel is not closed yet")

        drawIdle(on: terminal)
        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): already connected")
        XCTAssertEqual(typed(session), command + "\r\u{1b}", "no Enter was pressed")
        XCTAssertTrue(sink.deliveries.isEmpty)
    }

    /// If Escape leaves the panel open, the pointer is on Continue and Enter closes it from there.
    func testAPanelThatKeepsItselfOpenIsLeftThroughContinue() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand)
        try draw("status-panel", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        let escaped = try await waitUntil { typed(session) == command + "\r\u{1b}" }
        XCTAssertTrue(escaped)

        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()
        let entered = try await waitUntil { typed(session) == command + "\r\u{1b}\r" }
        XCTAssertTrue(entered, "typed: \(typed(session).debugDescription)")

        drawIdle(on: terminal)
        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()
        XCTAssertEqual(try XCTUnwrap(try answer(to: request)).message,
                       "1 Claude Code session is open in linkC.\n\(projectName): already connected")
    }

    /// The first item is Disconnect: with the pointer there, the pointer is moved down to Continue, the screen is
    /// read, and only then is Enter pressed.
    func testEnterIsNeverPressedWhileDisconnectIsHighlighted() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand)
        try draw("status-panel-disconnect-highlighted", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        let escaped = try await waitUntil { typed(session) == command + "\r\u{1b}" }
        XCTAssertTrue(escaped)

        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()
        let moved = try await waitUntil { typed(session) == command + "\r\u{1b}\u{1b}[B\u{1b}[B" }
        XCTAssertTrue(moved, "typed: \(typed(session).debugDescription)")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(typed(session), command + "\r\u{1b}\u{1b}[B\u{1b}[B", "no Enter while the pointer was on Disconnect")

        try draw("status-panel", on: terminal)
        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()
        let entered = try await waitUntil { typed(session) == command + "\r\u{1b}\u{1b}[B\u{1b}[B\r" }
        XCTAssertTrue(entered, "typed: \(typed(session).debugDescription)")

        drawIdle(on: terminal)
        clock.advance(RemoteControl.answerSettle)
        coordinator.handleRemoteControl()
        XCTAssertEqual(try XCTUnwrap(try answer(to: request)).message,
                       "1 Claude Code session is open in linkC.\n\(projectName): already connected")
    }

    func testAFailureIsAnsweredAndTheUserIsToldToo() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { !typed(session).isEmpty }
        XCTAssertTrue(typedCommand)

        try draw("failed", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, """
            1 Claude Code session is open in linkC.
            \(projectName): failed: \(subscriptionFailure)
            """)
        let notice = try XCTUnwrap(sink.deliveries.first)
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertEqual(notice.body, "\(projectName): \(subscriptionFailure)")
    }

    func testASessionIsNamedByItsSidebarTitle() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        coordinator.sessionTitles = { [id = session.id] in [id: "Fix the relay"] }
        drawIdle(on: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName) · Fix the relay\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    // MARK: - Which sessions

    func testOnlyRunningClaudeSessionsAreTypedInto() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (claude, claudeTerminal) = try await openSession(coordinator)
        let (codex, codexTerminal) = try await openSession(coordinator, agent: .codex)
        let (ended, endedTerminal) = try await openSession(coordinator, state: .ended)
        for terminal in [claudeTerminal, codexTerminal, endedTerminal] { drawIdle(on: terminal) }
        _ = try ask()

        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { !typed(claude).isEmpty }
        XCTAssertTrue(typedCommand)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(codex), "")
        XCTAssertEqual(typed(ended), "")
        XCTAssertEqual(coordinator.remoteControl.runs.keys.sorted(), [claude.id])
    }

    func testNoClaudeSessionIsAnsweredAtOnce() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        _ = try await openSession(coordinator, agent: .codex)
        let request = try ask()

        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.message, "No Claude Code session is open in linkC.")
    }

    // MARK: - Busy sessions

    /// A session still working is never typed into. The answer does not wait for it: it says the session is
    /// in progress, and linkC goes on, typing once it is idle.
    func testABusySessionIsAnsweredInProgressAndTypedIntoOnceIdle() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator, state: .working)
        drawIdle(on: terminal)
        let request = try ask()

        coordinator.handleRemoteControl()
        clock.advance(RemoteControl.answerWithin - 1)
        coordinator.handleRemoteControl()
        XCTAssertNil(try answer(to: request), "the answer waits for its deadline")
        clock.advance(2)
        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertTrue(result.ok, "in progress is not a failure")
        XCTAssertEqual(result.message, """
            1 Claude Code session is open in linkC.
            \(projectName): still in progress; linkC keeps working on it and tells you if it fails
            """)
        XCTAssertEqual(typed(session), "")
        XCTAssertFalse(coordinator.remoteControl.isEmpty, "linkC is still on it")

        coordinator.store.updateState(id: session.id, to: .finished)
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    func testASessionThatStaysBusyFailsLoudlyAfterTheOpeningPromptsWait() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator, state: .working)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        clock.advance(RemoteControl.answerWithin + 1)
        coordinator.handleRemoteControl()
        XCTAssertNotNil(try answer(to: request))

        clock.advance(AppCoordinator.pasteNegotiationTimeout)
        coordinator.handleRemoteControl()

        XCTAssertEqual(typed(session), "")
        let notice = try XCTUnwrap(sink.deliveries.first)
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertEqual(notice.body, "\(projectName): still busy after 2 minutes")
        XCTAssertTrue(coordinator.remoteControl.isEmpty)
    }

    /// A session that ends before it is typed into, or the user closes, is not a failure to tell the user about:
    /// the answer says it was closed and nothing else is said.
    func testASessionThatEndsFirstIsReportedClosedWithNoNotice() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator, state: .working)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        coordinator.store.updateState(id: session.id, to: .ended)

        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): failed: session closed")
        XCTAssertTrue(sink.deliveries.isEmpty)
        XCTAssertTrue(coordinator.remoteControl.isEmpty)
    }

    func testASessionTheUserClosesMidRunIsReportedClosedWithNoNotice() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask()
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { !typed(session).isEmpty }
        XCTAssertTrue(typedCommand)

        coordinator.stopSession(session.id)
        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, "1 Claude Code session is open in linkC.\n\(projectName): failed: session closed")
        XCTAssertTrue(sink.deliveries.isEmpty)
        coordinator.handleRemoteControl()
        XCTAssertTrue(sink.deliveries.isEmpty)
    }

    // MARK: - Requests

    /// A session already being turned on is not typed into a second time by another request: the new request
    /// waits for the same run.
    func testASecondRequestJoinsTheRunInProgress() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let first = try ask()
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand)

        let second = try ask()
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "/remote-control \(projectName)\r", "typed once")

        try draw("connected", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        for request in [first, second] {
            XCTAssertEqual(try answer(to: request)?.message, "1 Claude Code session is open in linkC.\n\(projectName): connected")
        }
    }

    /// A run that is done is still what an unanswered request reports: a request arriving before that one is
    /// answered keeps the run, instead of starting another whose result would replace it.
    func testANewRequestKeepsTheFinishedRunAnUnansweredRequestStillReferences() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (first, firstTerminal) = try await openSession(coordinator)
        let (_, busyTerminal) = try await openSession(coordinator, state: .working)
        drawIdle(on: firstTerminal)
        drawIdle(on: busyTerminal)
        let early = try ask()
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { typed(first) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand)
        try draw("connected", on: firstTerminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        let finished = try XCTUnwrap(coordinator.remoteControl.runs[first.id])
        XCTAssertEqual(finished.outcome, .connected)
        XCTAssertNil(try answer(to: early), "the other session is still busy")

        _ = try ask()
        coordinator.handleRemoteControl()

        XCTAssertEqual(coordinator.remoteControl.runs[first.id], finished, "the run is kept, not replaced")
        clock.advance(RemoteControl.answerWithin)
        coordinator.handleRemoteControl()
        let message = try XCTUnwrap(try answer(to: early)).message
        XCTAssertTrue(message.contains("\(projectName): connected"), message)
        XCTAssertFalse(message.contains("already connected"), message)
        XCTAssertEqual(typed(first), "/remote-control \(projectName)\r", "typed once")
    }

    func testARequestFromBeforeLinkCWasRunningIsRefused() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        let request = try ask(createdAt: clock.now().addingTimeInterval(-120))

        coordinator.handleRemoteControl()

        let result = try XCTUnwrap(try answer(to: request))
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("seconds old (linkC was not running to see it in time)"), result.message)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "")
    }

    func testAnAnswerNobodyCollectedIsClearedAsRequestsAreAnswered() throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let old = try ask()
        try requests.answer(old.id, with: .refused("no"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-600)],
            ofItemAtPath: requests.directory.appendingPathComponent("\(old.id).result.json").path)
        let fresh = try ask()

        coordinator.handleRemoteControl()

        XCTAssertNil(try answer(to: old), "the uncollected answer is cleared")
        XCTAssertNotNil(try answer(to: fresh))
    }

    /// The sweep runs it: a request left in the folder is acted on by an ordinary pass.
    func testASweepPassActsOnARequest() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        _ = try ask()

        await coordinator.runSweepTickForTests()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// Like the open and handoff folders, the request folder is watched while linkC runs and not after it quits.
    func testShuttingDownStopsWatchingTheRequestFolder() throws {
        let coordinator = makeCoordinator()
        try coordinator.start()
        XCTAssertNotNil(coordinator.remoteControlRequestWatcher, "watched while linkC runs")

        coordinator.shutdown()

        XCTAssertNil(coordinator.remoteControlRequestWatcher)
    }

    // MARK: - The relay waits

    /// With the command typed and no result yet, a message for the session is not pasted over the screen the
    /// run is reading: it waits, and goes in once the run is over.
    func testTheRelayDeliversNoMessageWhileARunWatchesTheSession() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand)
        let inbox = InboxStore(workspaceRoot: folder)
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "a note from the peer")

        coordinator.dispatchMessages(workspacePath: folder, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), command + "\r", "nothing is delivered while the run watches")
        XCTAssertEqual(try inbox.fetchPending().count, 1, "the message stays queued")

        try draw("connected", on: terminal)
        clock.advance(1)
        coordinator.handleRemoteControl()
        coordinator.dispatchMessages(workspacePath: folder, inboxStore: inbox)

        let delivered = try await waitUntil { typed(session).contains("a note from the peer") }
        XCTAssertTrue(delivered, "typed: \(typed(session).debugDescription)")
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A task waits the same way, and the wait is not counted against the session as a refusal to take pastes.
    func testTheRelayDeliversNoTaskWhileARunWatchesTheSession() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        let command = "/remote-control \(projectName)"
        let typedCommand = try await waitUntil { typed(session) == command + "\r" }
        XCTAssertTrue(typedCommand)
        let inbox = InboxStore(workspaceRoot: folder)
        let task = try inbox.createTask(from: .codex, to: .claude, prompt: "build the thing", files: [])

        clock.advance(AppCoordinator.pasteNegotiationTimeout + 60)
        coordinator.dispatchTasks(workspacePath: folder, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), command + "\r", "nothing is delivered while the run watches")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued, "still waiting, not expired")

        try draw("connected", on: terminal)
        coordinator.handleRemoteControl()
        coordinator.dispatchTasks(workspacePath: folder, inboxStore: inbox)

        let delivered = try await waitUntil { typed(session).contains("build the thing") }
        XCTAssertTrue(delivered, "typed: \(typed(session).debugDescription)")
    }

    // MARK: - A draft or a menu in the way

    /// The user pressing a key, which the sweep sees only as the time of it.
    private func userPresses(in terminal: TerminalSession) {
        terminal.onUserInput?()
    }

    /// The placeholder screen with its composer row holding `content` as the agent CLI writes it: the dim example of
    /// a new session's empty box, or plain text, whose caret is the terminal's own cursor.
    private func drawComposerRow(_ content: String, on terminal: TerminalSession) throws {
        terminal.terminalView.feed(text: try CodexScreenFixture.terminalInput(
            "claude-remote-control-placeholder", replacing: "Try", with: "│ > \(content)\u{1b}[96G│"))
    }

    /// Text in the composer that is not dim is the user's: the command would be appended to it and sent with it.
    /// The screen says so, whatever keys were or were not seen. Nothing is typed, and when the wait runs out the
    /// notice says what was in the way.
    func testADraftOnTheScreenIsNeverTypedIntoAndTheFailureSaysSo() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try draw("draft", on: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()
        clock.advance(30)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "")
        XCTAssertTrue(sink.deliveries.isEmpty)

        clock.advance(AppCoordinator.pasteNegotiationTimeout)
        coordinator.handleRemoteControl()

        XCTAssertEqual(typed(session), "")
        let notice = try XCTUnwrap(sink.deliveries.first)
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertEqual(notice.body, "\(projectName): unsent text in its prompt")
    }

    /// A draft sent or cleared while linkC waits lets the command go in.
    func testADraftTheUserSendsLetsTheCommandGoIn() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try draw("draft", on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        clock.advance(30)
        coordinator.handleRemoteControl()
        XCTAssertEqual(typed(session), "")

        userPresses(in: terminal)
        drawIdle(on: terminal)
        clock.advance(11)
        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// A lone Esc or Shift+Tab leaves nothing in the prompt: with it empty on screen the command goes in once
    /// the user has been quiet for a while.
    func testALoneKeyWithAnEmptyPromptLeavesNoDraft() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        userPresses(in: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "", "the user is typing")

        clock.advance(11)
        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// The empty box's example is drawn dim, and no cell of it is inverse: not a draft.
    func testTheDimmedExampleInAnEmptyPromptIsNotADraft() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try drawComposerRow("\u{1b}[2mTry \"fix typecheck errors\"\u{1b}[22m", on: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// Nothing is typed into a composer holding `content`, and the notice says why.
    private func assertDraftIsNeverTypedInto(_ content: String) async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try drawComposerRow(content, on: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()
        clock.advance(30)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "", content.debugDescription)

        clock.advance(AppCoordinator.pasteNegotiationTimeout)
        coordinator.handleRemoteControl()
        XCTAssertEqual(typed(session), "")
        XCTAssertEqual(sink.deliveries.first?.body, "\(projectName): unsent text in its prompt")
    }

    /// A single letter, with the terminal's cursor after it, is the user's text.
    func testADraftOfOnePlainLetterIsNeverTypedInto() async throws {
        try await assertDraftIsNeverTypedInto("a\u{1b}[?25h")
    }

    /// So is a letter drawn inverse: only dim is left out of what the screen shows.
    func testADraftOfOneInverseLetterIsNeverTypedInto() async throws {
        try await assertDraftIsNeverTypedInto("\u{1b}[7ma\u{1b}[27m")
    }

    /// A draft that something other than typing put in the prompt (a rewind, a history search) is still a draft:
    /// the screen is the signal, and no key was pressed.
    func testADraftTheUserDidNotTypeIsStillADraft() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator, state: .waitingPermission)
        userPresses(in: terminal)
        coordinator.store.updateState(id: session.id, to: .ready)
        try draw("draft", on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        clock.advance(30)

        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(typed(session), "", "keys that answered the agent's question do not let a draft through")
    }

    /// The user's own keys, however briefly ago, keep the command back for ten seconds.
    func testTheCommandWaitsTenSecondsAfterTheUsersLastKey() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        drawIdle(on: terminal)
        userPresses(in: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()
        clock.advance(9)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "", "nine seconds is not ten")

        clock.advance(1.5)
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// A session still starting, or waiting for permission, has an empty prompt on screen and is not typed into
    /// until it is ready.
    private func assertASessionIn(_ state: SessionState) async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator, state: state)
        drawIdle(on: terminal)
        _ = try ask()

        coordinator.handleRemoteControl()
        clock.advance(30)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "", "\(state) is not ready for typing")

        coordinator.store.updateState(id: session.id, to: .ready)
        coordinator.handleRemoteControl()
        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "once ready, typed: \(typed(session).debugDescription)")
    }

    func testASessionStillStartingWithAnEmptyPromptIsNotTypedInto() async throws {
        try await assertASessionIn(.starting)
    }

    func testASessionWaitingForPermissionWithAnEmptyPromptIsNotTypedInto() async throws {
        try await assertASessionIn(.waitingPermission)
    }

    /// A help or status screen, or bash mode, has no prompt to type into: nothing is typed, and the notice says so.
    func testAScreenWithNoPromptIsNeverTypedIntoAndTheFailureSaysSo() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        terminal.terminalView.feed(text: "\u{1b}[2J\u{1b}[H  Status\r\n  Version: 2.1.335\r\n  Model: Opus 4.7\r\n\r\n  Esc to close")
        _ = try ask()

        coordinator.handleRemoteControl()
        clock.advance(30)
        coordinator.handleRemoteControl()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(typed(session), "")

        clock.advance(AppCoordinator.pasteNegotiationTimeout)
        coordinator.handleRemoteControl()

        XCTAssertEqual(typed(session), "")
        let notice = try XCTUnwrap(sink.deliveries.first)
        XCTAssertEqual(notice.body, "\(projectName): no prompt on its screen")
    }

    /// A healthy session with a tall status line under its prompt box is found and typed into.
    func testASessionWithATallStatusLineIsTypedInto() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        // The same screen with the footer's pill gone: not connected yet.
        terminal.terminalView.feed(text: try CodexScreenFixture.terminalInput(
            "claude-remote-control-tall-status", replacing: "? for shortcuts", with: "  ? for shortcuts"))
        _ = try ask()
        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }

    /// Another picker has the digits and Enter: nothing is typed, and the notice says a menu is open.
    func testAnOpenMenuIsNeverTypedIntoAndTheFailureSaysSo() async throws {
        for picker in ["model-picker", "resume-picker"] {
            let coordinator = makeCoordinator()
            defer { stopAll(coordinator) }
            let (session, terminal) = try await openSession(coordinator)
            try draw(picker, on: terminal)
            _ = try ask()

            coordinator.handleRemoteControl()
            clock.advance(30)
            coordinator.handleRemoteControl()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(typed(session), "", picker)

            clock.advance(AppCoordinator.pasteNegotiationTimeout)
            coordinator.handleRemoteControl()

            XCTAssertEqual(typed(session), "", picker)
            let notice = try XCTUnwrap(sink.deliveries.last, picker)
            XCTAssertEqual(notice.body, "\(projectName): a menu is open in it", picker)
        }
    }

    /// The menu closes while linkC waits: the command goes in.
    func testTheCommandIsTypedOnceTheMenuCloses() async throws {
        let coordinator = makeCoordinator()
        defer { stopAll(coordinator) }
        let (session, terminal) = try await openSession(coordinator)
        try draw("model-picker", on: terminal)
        _ = try ask()
        coordinator.handleRemoteControl()
        clock.advance(5)
        coordinator.handleRemoteControl()
        XCTAssertEqual(typed(session), "")

        drawIdle(on: terminal)
        coordinator.handleRemoteControl()

        let typedCommand = try await waitUntil { typed(session) == "/remote-control \(projectName)\r" }
        XCTAssertTrue(typedCommand, "typed: \(typed(session).debugDescription)")
    }
}
