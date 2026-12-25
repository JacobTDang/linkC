import XCTest
import os
@testable import LinkCKit

/// A text the user sends from the prompt bar straight to a session: typed into its terminal as they would type it,
/// at once and unframed, or held or refused with a reason.
@MainActor
final class AppCoordinatorDirectSendTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!
    private var coordinators: [AppCoordinator] = []

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-direct-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for coordinator in coordinators {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        coordinators = []
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// The real clock, moved ahead: a terminal stamps the moment paste came on with the real one.
    private final class ManualDate: Sendable {
        private let ahead = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        func advance(_ seconds: TimeInterval) { ahead.withLock { $0 += seconds } }
        func now() -> Date { Date().addingTimeInterval(ahead.withLock { $0 }) }
    }

    private struct NullSink: NotificationSink {
        func deliver(id: String, title: String, body: String) {}
    }

    private var folder: String { ProjectPath.canonical(tempDir.path) }

    /// Agents are a script that turns bracketed paste on (unless `paste` is false) and records what it is typed.
    private func makeCoordinator(paste: Bool = true, gap: TimeInterval = 0, date: ManualDate = ManualDate()) throws -> AppCoordinator {
        let script = tempDir.appendingPathComponent("agent.sh")
        try """
        #!/bin/sh
        stty -echo -icanon -icrnl 2>/dev/null
        \(paste ? "printf '\\033[?2004h'" : ":")
        exec /bin/cat > "\(tempDir.path)/typed-$LINKC_SESSION"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let settingsDir = tempDir.appendingPathComponent("settings")
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(), hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: NullSink(), now: { Date() }),
            claudePath: script.path, settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            agentPathResolver: { _ in script.path }, modelSettings: { .seeded }, modelLists: TestModelLists.none,
            deliverySettle: 0, injectionGap: gap, now: { date.now() }, isWatching: { _ in false })
        coordinators.append(coordinator)
        return coordinator
    }

    /// A session of `agent` in `state`, whose terminal has turned paste on.
    private func session(
        _ coordinator: AppCoordinator, _ agent: AgentKind = .claude, state: SessionState = .finished, paste: Bool = true
    ) async throws -> Session {
        let session = try coordinator.newSession(cwd: folder, agent: agent, select: false)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        terminal.terminalView.getTerminal().resize(cols: 120, rows: 40)
        // Made once the script has set the terminal up: before that a Return would reach it as a line feed.
        try await poll("the agent never started") {
            FileManager.default.fileExists(atPath: self.tempDir.appendingPathComponent("typed-\(session.id)").path)
        }
        if paste { try await poll("paste never came on") { terminal.acceptsPaste } }
        coordinator.store.updateState(id: session.id, to: state)
        return try XCTUnwrap(coordinator.store.session(id: session.id))
    }

    private func poll(_ message: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<TestWait.polls {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message)
    }

    private func typed(_ id: String) -> String {
        (try? String(contentsOf: tempDir.appendingPathComponent("typed-\(id)"), encoding: .utf8)) ?? ""
    }

    private func expectTyped(_ text: String, into id: String) async throws {
        try await poll("the terminal never got its Return") { self.typed(id).hasSuffix("\r") }
        XCTAssertEqual(typed(id), text)
    }

    private func show(_ rows: [String], in session: Session, _ coordinator: AppCoordinator) throws {
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        terminal.terminalView.feed(text: "\u{1b}[2J\u{1b}[H" + rows.joined(separator: "\r\n"))
    }

    private static let emptyPrompt = ["⏺ done", "────────────────", "❯ ", "────────────────", "  ? for shortcuts"]
    private static let draftPrompt = ["⏺ done", "────────────────", "❯ half a thought", "────────────────", "  ? for shortcuts"]
    private static let permission = ["  Do you want to proceed?", "  ❯ 1. Yes", "    2. No"]

    // MARK: - Auto-accept's answer to a move

    func testAMoveIsAnsweredOnceTheHighlightIsOnYes() async throws {
        let coordinator = try makeCoordinator()
        coordinator.acceptsPermissions = { _ in true }
        let session = try await session(coordinator)
        try show(DirectoryMovePromptTests.rows(), in: session, coordinator)
        coordinator.sampleAgentStates()
        try await poll("it never moved the highlight") { !self.typed(session.id).isEmpty }
        coordinator.sampleAgentStates()
        XCTAssertEqual(typed(session.id), "\u{1b}[B", "no Return before the highlight is seen on yes, and no second try")

        try show(DirectoryMovePromptTests.rows(onYes: true), in: session, coordinator)
        try await expectTyped("\u{1b}[B\r", into: session.id)
    }

    func testAMoveIsLeftToTheUserWithoutAutoAcceptOrOnceTheyAnswer() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        try show(DirectoryMovePromptTests.rows(), in: session, coordinator)
        coordinator.sampleAgentStates()
        coordinator.acceptsPermissions = { _ in true }
        try show(DirectoryMovePromptTests.rows(onYes: true), in: session, coordinator)
        coordinator.sampleAgentStates()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(typed(session.id), "")
    }

    /// The folder's settings come with it, so it must be one whose prompts are accepted too.
    func testAMoveThatGivesMoreAwayNeedsACoveredFolder() async throws {
        let coordinator = try makeCoordinator()
        coordinator.acceptsPermissions = { _ in true }
        let session = try await session(coordinator)
        func ask(onYes: Bool = false) throws {
            let folder = ["/usr/lib", "This directory pre-approves Bash(*)"]
            try show(DirectoryMovePromptTests.rows(folder, yes: "Yes, trust this repository", onYes: onYes), in: session, coordinator)
        }
        try ask()
        coordinator.sampleAgentStates()
        coordinator.acceptsMoves = { $0 == "/usr" }
        coordinator.sampleAgentStates()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(typed(session.id), "")

        coordinator.acceptsMoves = { $0 == "/usr/lib" }
        coordinator.sampleAgentStates()
        try await poll("it never moved the highlight") { !self.typed(session.id).isEmpty }
        try ask(onYes: true)
        try await expectTyped("\u{1b}[B\r", into: session.id)
    }

    // MARK: - Typed

    /// The text alone, then Return: no peer-note frame, and nothing queued in the project's inbox.
    func testTheTextIsTypedAsTheUserWouldTypeIt() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)

        try await expectTyped("ship it\r", into: session.id)
        XCTAssertEqual(try InboxStore(workspaceRoot: folder).fetchPending(), [])
    }

    /// Every agent keeps what is typed while it works for its next turn, so a working session is typed into at once.
    func testAWorkingSessionIsTypedIntoAtOnce() async throws {
        let coordinator = try makeCoordinator()
        for agent in [AgentKind.claude, .codex] {
            let session = try await session(coordinator, agent, state: .working)
            XCTAssertEqual(coordinator.sendDirectly("and the docs", to: session.id), .sent, agent.rawValue)
            try await expectTyped("and the docs\r", into: session.id)
        }
    }

    func testATextOfSeveralLinesIsOnePaste() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)

        XCTAssertEqual(coordinator.sendDirectly("one\r\ntwo\rthree", to: session.id), .sent)

        try await expectTyped("\u{1b}[200~one\ntwo\nthree\u{1b}[201~\r", into: session.id)
    }

    /// A worker the user writes to is theirs, as when they type in its terminal.
    func testAWorkerTheUserSendsToBecomesTheirs() async throws {
        let coordinator = try makeCoordinator()
        let session = try coordinator.newSession(cwd: folder, agent: .codex, select: false, asWorker: true)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        try await poll("paste never came on") { terminal.acceptsPaste }
        coordinator.store.updateState(id: session.id, to: .ready)

        XCTAssertEqual(coordinator.sendDirectly("carry on", to: session.id), .sent)

        XCTAssertEqual(coordinator.store.session(id: session.id)?.isWorker, false)
    }

    /// The relay keeps off a terminal linkC has just typed into, so its next message does not land in this one.
    func testTheRelaysInjectionGapCountsFromTheText() async throws {
        let coordinator = try makeCoordinator(gap: 2)
        let session = try await session(coordinator)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)

        XCTAssertFalse(coordinator.injectionGapElapsed(sessionId: session.id))
    }

    // MARK: - Held

    func testAStartingSessionIsWaitedFor() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, state: .starting)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .waiting("Claude is still starting"))
        XCTAssertNil(coordinator.lastInjectionAt[session.id])

        coordinator.store.updateState(id: session.id, to: .ready)
        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)
    }

    /// DeepSeek's chat keeps keys pressed during a run without showing them: what the user began there cannot be
    /// read until its prompt is back, so the text waits for that.
    func testKeysPressedDuringADshRunAreWaitedOut() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, .codex, state: .working)
        coordinator.store.updateAgentKind(id: session.id, to: .dsh)
        coordinator.remoteControl.lastUserInput[session.id] = Date().addingTimeInterval(1)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id),
                       .waiting("DeepSeek holds keys you pressed there until its run ends"))

        coordinator.remoteControl.lastUserInput[session.id] = Date().addingTimeInterval(-60)
        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent, "pressed before the run: it took them")
    }

    /// The prompt the session was opened with goes first.
    func testAWaitingOpeningPromptGoesFirst() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        coordinator.openingPrompts[session.id] = OpeningPrompt(text: "first", since: Date())

        XCTAssertEqual(coordinator.sendDirectly("second", to: session.id), .waiting("Claude has not been given its first prompt yet"))

        coordinator.openingPrompts[session.id] = nil
        XCTAssertEqual(coordinator.sendDirectly("second", to: session.id), .sent)
    }

    /// What linkC typed a moment ago may still sit in the prompt, waiting for its Return.
    func testATextWaitsOutWhatLinkCJustTyped() async throws {
        let date = ManualDate()
        let coordinator = try makeCoordinator(gap: 2, date: date)
        let session = try await session(coordinator)
        coordinator.recordInjection(sessionId: session.id, text: "a peer note")

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .waiting("linkC typed into Claude a moment ago"))

        date.advance(2)
        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)
    }

    /// The relay's own rule: an agent that has not turned paste on is waited for, and once it has sat idle past the
    /// paste wait the text goes out as one line.
    func testWithoutPasteTheTextWaitsAndThenGoesAsOneLine() async throws {
        let date = ManualDate()
        let coordinator = try makeCoordinator(paste: false, date: date)
        let session = try await session(coordinator, paste: false)

        XCTAssertEqual(coordinator.sendDirectly("one\ntwo", to: session.id), .waiting("Claude is not ready for input yet"))

        date.advance(AppCoordinator.pasteNegotiationTimeout + 1)
        XCTAssertEqual(coordinator.sendDirectly("one\ntwo", to: session.id), .sent)
        try await expectTyped("one two\r", into: session.id)
    }

    // MARK: - Refused

    private func expectRefused(
        _ reason: String, _ coordinator: AppCoordinator, _ id: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(coordinator.sendDirectly("ship it", to: id), .refused(reason), file: file, line: line)
        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed", file: file, line: line)
    }

    func testAnEndedSessionIsRefused() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        coordinator.stopSession(session.id)

        expectRefused("that session has ended", coordinator, session.id)
    }

    /// The child is gone and its session is not dropped yet.
    func testASessionWhoseTerminalExitedIsRefused() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        terminal.onTerminated = nil
        terminal.terminate()
        try await poll("the child never exited") { !terminal.isRunning }

        expectRefused("Claude has exited", coordinator, session.id)
    }

    func testASessionARemoteControlRunHoldsIsRefused() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        var run = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)
        _ = run.advance(reading: .nothing, isReadyToType: true, blockedBy: nil, now: Date())
        coordinator.remoteControl.runs[session.id] = run
        XCTAssertTrue(coordinator.remoteControl.holds(session.id))

        expectRefused("Remote Control is being turned on in Claude", coordinator, session.id)
    }

    func testADraftInTheSessionsPromptIsNotAppendedTo() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        try show(Self.draftPrompt, in: session, coordinator)

        expectRefused("Claude's prompt already holds a draft: send or clear it there first", coordinator, session.id)

        try show(Self.emptyPrompt, in: session, coordinator)
        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)
    }

    /// The dimmed example an empty prompt shows is the agent's own.
    func testTheExampleInAnEmptyPromptIsNotADraft() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        var rows = Self.emptyPrompt
        rows[2] = "❯ \u{1b}[2mTry \"fix lint errors\"\u{1b}[0m"
        try show(rows, in: session, coordinator)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)
    }

    /// Typed over a question, the text's Return would answer it.
    func testAQuestionOnScreenIsNotAnswered() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, state: .waitingPermission)
        try show(Self.permission, in: session, coordinator)

        expectRefused("Claude is asking something: answer it there first", coordinator, session.id)
    }

    /// Claude's state says permission until the answered tool ends; its prompt back on screen says it is answered.
    func testAnAnsweredQuestionIsNotWaitedOn() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, state: .waitingPermission)
        try show(Self.emptyPrompt, in: session, coordinator)

        XCTAssertEqual(coordinator.sendDirectly("ship it", to: session.id), .sent)
    }

    /// An agent whose screen linkC cannot read is taken at its state.
    func testAnUnreadableScreenAskingForPermissionIsRefused() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, .cursor, state: .waitingPermission)

        expectRefused("Cursor is asking something: answer it there first", coordinator, session.id)
    }

    /// Crush's permission box never reaches the session's state: its screen alone says it asks.
    func testAQuestionTheStateDoesNotShowIsNotAnswered() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator, .codex, state: .working)
        coordinator.store.updateAgentKind(id: session.id, to: .crush)
        try show(try CodexScreenFixture.rows("crush-0.101.0-permission"), in: session, coordinator)

        expectRefused("Crush is asking something: answer it there first", coordinator, session.id)
    }

    func testAScreenWithNoPromptIsRefused() async throws {
        let coordinator = try makeCoordinator()
        let session = try await session(coordinator)
        try show(["  Help", "  /clear  start over"], in: session, coordinator)

        expectRefused("Claude shows no prompt to type into", coordinator, session.id)
    }

    // MARK: - The target

    private func target(_ coordinator: AppCoordinator, _ labelled: Set<String>, in project: String? = nil) -> PromptBarTarget? {
        coordinator.promptBarTarget(in: project ?? folder, labelled: labelled, projectOf: { $0.cwd })
    }

    func testTheTargetIsTheLabelledSessionOfTheProject() async throws {
        let coordinator = try makeCoordinator()
        let plain = try await session(coordinator)
        let orch = try await session(coordinator, .codex)
        coordinator.sessionTitles = { [orch.id: "Release work"] }

        XCTAssertNil(target(coordinator, []))
        XCTAssertEqual(target(coordinator, [orch.id]), PromptBarTarget(sessionId: orch.id, title: "Release work", agent: .codex))
        XCTAssertEqual(target(coordinator, [orch.id], in: tempDir.path)?.sessionId, orch.id, "whatever the folder's spelling")
        XCTAssertNil(target(coordinator, [orch.id], in: "/somewhere/else"))
        XCTAssertEqual(target(coordinator, [plain.id])?.title, plain.title)
    }

    /// Of several, the selected one; with none of them selected, the one opened last.
    func testOfSeveralTheSelectedOneElseTheLastOpenedIsTheTarget() async throws {
        let coordinator = try makeCoordinator()
        let first = try await session(coordinator)
        let second = try await session(coordinator)
        let other = try await session(coordinator)

        coordinator.terminals.select(other.id)
        XCTAssertEqual(target(coordinator, [first.id, second.id])?.sessionId, second.id)
        coordinator.terminals.select(first.id)
        XCTAssertEqual(target(coordinator, [first.id, second.id])?.sessionId, first.id)
        coordinator.store.updateState(id: first.id, to: .ended)
        XCTAssertEqual(target(coordinator, [first.id, second.id])?.sessionId, second.id, "an ended one is no target")
    }

    /// The services the app builds the bar with carry both ends: what is on the line is what is typed into.
    func testTheAppsBarSendsToTheLabelledSession() async throws {
        let coordinator = try makeCoordinator()
        let orch = try await session(coordinator)
        let folder = self.folder
        let bar = PromptBar(services: coordinator.promptBarServices(
            folder: { folder }, labelled: { [orch.id] }, readLists: TestModelLists.none, listFolder: { _, _ in [] }))
        bar.opened()
        bar.text = "ship it"

        bar.submit()

        XCTAssertEqual(bar.text, "")
        try await expectTyped("ship it\r", into: orch.id)
    }
}
