import XCTest
import os
@testable import LinkCKit

/// A wall clock a test moves forward instantly instead of sleeping through a threshold.
private final class ControllableClock: Sendable {
    private let box: OSAllocatedUnfairLock<Date>
    init(_ initial: Date = Date()) { box = OSAllocatedUnfairLock(initialState: initial) }
    func set(_ date: Date) { box.withLock { $0 = date } }
    func advance(_ seconds: TimeInterval) { box.withLock { $0 = $0.addingTimeInterval(seconds) } }
    func now() -> Date { box.withLock { $0 } }
}

final class AppCoordinatorWatchdogTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-watchdog-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    final class RecordingSink: NotificationSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _deliveries: [(id: String, title: String, body: String)] = []
        var deliveries: [(id: String, title: String, body: String)] {
            lock.lock(); defer { lock.unlock() }; return _deliveries
        }
        func deliver(id: String, title: String, body: String) {
            lock.lock(); _deliveries.append((id, title, body)); lock.unlock()
        }
    }

    /// A mock agent that negotiates bracketed paste (so the relay will deliver to it) and then
    /// copies its input through, like a real CLI's raw-mode loop.
    @MainActor
    private func makeCoordinator(
        sink: NotificationSink = RecordingSink(),
        now: @escaping @MainActor @Sendable () -> Date = Date.init
    ) -> AppCoordinator {
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            let scriptContent = "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n"
            try? scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = (try? FileManager.default.attributesOfItem(atPath: scriptURL.path)) ?? [:]
            attrs[.posixPermissions] = 0o755
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }
        let settingsDir = tempDir.appendingPathComponent("settings")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: scriptURL.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            agentPathResolver: { _ in scriptURL.path },
            modelLists: TestModelLists.none,
            deliverySettle: 0,
            turnEndQuietPeriod: 0.0,
            now: now,
            isWatching: { _ in false }
        )
        return coordinator
    }

    @MainActor
    private func waitUntil(_ predicate: @MainActor () -> Bool, iterations: Int = TestWait.polls) async throws -> Bool {
        for _ in 0..<iterations {
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    /// The quiet clock starts when a screen is first sampled and only restarts when the screen
    /// really changes — a spinner redrawing its timer must not count.
    @MainActor
    func testTheQuietClockRestartsOnlyWhenTheScreenChanges() async throws {
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        let term = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        term.terminalView.getTerminal().resize(cols: 120, rows: 40)
        let ready = try await waitUntil { term.acceptsPaste }
        XCTAssertTrue(ready, "the mock agent never negotiated bracketed paste")

        coordinator.sampleAgentStates()
        let firstSeen = try XCTUnwrap(coordinator.screenUnchangedSince(session.id))

        clock.advance(60)
        term.terminalView.feed(text: "✻ Percolating… (12s · ↓ 115 tokens)\r\n")
        XCTAssertTrue(term.screenSnapshot().rows.contains { $0.contains("Percolating") })
        coordinator.sampleAgentStates()
        XCTAssertEqual(coordinator.screenUnchangedSince(session.id), firstSeen, "a spinner row is not progress")

        clock.advance(60)
        term.terminalView.feed(text: "Ran 1 shell command\r\n")
        XCTAssertTrue(term.recentOutput(lines: 5).contains("Ran 1 shell command"))
        coordinator.sampleAgentStates()
        XCTAssertEqual(coordinator.screenUnchangedSince(session.id), clock.now(), "real output restarts the clock")
    }

    /// The quiet clock only restarts when a sample sees the screen change. A worker that sat idle
    /// for a long time has an old clock, and the sample after a delivery may be seconds away (the
    /// sweep sleeps five seconds when nothing is in flight), so a relay pass in between would read
    /// the fresh task as a stall. Typing the brief in is the start of the work: the clock restarts
    /// there.
    @MainActor
    func testHandingAnIdleWorkerATaskRestartsItsQuietClock() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let term = try XCTUnwrap(coordinator.terminals.session(id: worker.id))
        let ready = try await waitUntil { term.acceptsPaste }
        XCTAssertTrue(ready, "the mock agent never negotiated bracketed paste")
        coordinator.store.updateState(id: worker.id, to: .ready)
        // The inbox stamps its rows off the real clock, so the past is sampled first and the
        // controllable clock then catches up to now: twenty quiet minutes, then the delivery.
        clock.set(Date().addingTimeInterval(-20 * 60))
        coordinator.sampleAgentStates()
        let lastChange = try XCTUnwrap(coordinator.screenUnchangedSince(worker.id))

        clock.set(Date())
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered)
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.state, .working)
        XCTAssertGreaterThan(try XCTUnwrap(coordinator.screenUnchangedSince(worker.id)), lastChange)

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNil(try inbox.task(id: task.id)?.stuckNotifiedAt, "a task handed over a moment ago is not stuck")
        XCTAssertTrue(sink.deliveries.filter { $0.title.contains("look stuck") }.isEmpty)
    }

    /// A note delivered to an idle session is the start of that session's next stretch of work,
    /// like a task: its quiet clock restarts.
    @MainActor
    func testDeliveringAMessageToAnIdleSessionRestartsItsQuietClock() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        let term = try XCTUnwrap(coordinator.terminals.session(id: peer.id))
        let ready = try await waitUntil { term.acceptsPaste }
        XCTAssertTrue(ready, "the mock agent never negotiated bracketed paste")
        coordinator.store.updateState(id: peer.id, to: .ready)
        clock.set(Date().addingTimeInterval(-20 * 60))
        coordinator.sampleAgentStates()
        let lastChange = try XCTUnwrap(coordinator.screenUnchangedSince(peer.id))

        clock.set(Date())
        _ = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "the schema changed")
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertTrue(try inbox.fetchPending().isEmpty, "the note was delivered")
        XCTAssertGreaterThan(try XCTUnwrap(coordinator.screenUnchangedSince(peer.id)), lastChange)
    }

    /// `switchModel` types `/model ...` into a session, which is not work being handed over. Into a
    /// session that hung mid-turn it must leave the quiet clock alone: restarting it would hide the
    /// hang for another 15 minutes.
    @MainActor
    func testSwitchingAWorkingSessionsModelDoesNotRestartItsQuietClock() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: { clock.now() })
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        let term = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        let started = try await waitUntil { term.isRunning }
        XCTAssertTrue(started, "the mock agent never started")
        coordinator.store.updateState(id: session.id, to: .working)
        clock.set(Date().addingTimeInterval(-20 * 60))
        coordinator.sampleAgentStates()
        let lastChange = try XCTUnwrap(coordinator.screenUnchangedSince(session.id))

        clock.set(Date())
        try coordinator.switchModel(in: ws, agent: .claude, to: "haiku")
        XCTAssertEqual(coordinator.screenUnchangedSince(session.id), lastChange, "a model switch is not progress")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id).count, 1,
                       "the text is still recorded, so the limit detector recognises its echo")
        XCTAssertNotNil(coordinator.lastInjectionAt[session.id], "and the injection gap still applies")
    }

    /// A brief typed into a session that never starts the task: after 10 minutes the delegator
    /// gets one line and the user one notification, and a second tick repeats neither.
    @MainActor
    func testANeverStartedTaskIsReportedOnceToTheDelegatorAndTheUser() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        let codex = try XCTUnwrap(coordinator.store.sessions.first(where: { $0.agentKind == .codex }))
        coordinator.store.updateState(id: codex.id, to: .ready)
        let ready = try await waitUntil { coordinator.terminals.session(id: codex.id)?.acceptsPaste ?? false }
        guard ready else { return XCTFail("the mock agent never negotiated bracketed paste") }
        // `pasteReadySince` is recorded off the real wall clock (see `TerminalSession.acceptsPaste`),
        // not the injected `now`; the controllable clock was frozen before that real negotiation
        // happened, so it must catch up here or dispatch's settle check reads negative and never
        // delivers. Matches `testDispatchWithholdsDeliveryUntilTheSettleMarginElapsesThenDelivers`.
        clock.set(Date())
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered)

        clock.advance(11 * 60)
        coordinator.processPendingMessages(workspacePath: ws)

        let notices = try inbox.load().messages.filter { $0.prompt.contains("looks stuck") }
        let notice = try XCTUnwrap(notices.first, "the delegator was told nothing, so the task was not delivered or the agent never ran")
        XCTAssertEqual(notices.count, 1, "the delegator is told once")
        XCTAssertTrue(notice.prompt.contains(task.shortId))
        XCTAssertTrue(notice.prompt.contains("never started"))
        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("never started") }.count, 1)
        XCTAssertNotNil(try inbox.task(id: task.id)?.stuckNotifiedAt)

        clock.advance(5 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.load().messages.filter { $0.prompt.contains("looks stuck") }.count, 1, "a second tick must not repeat it")
    }

    /// A worker sitting on a prompt for 5 minutes, and a worker whose screen has not changed for
    /// 15, are both stuck; when the screen moves again the mark clears and a later stall reports.
    @MainActor
    func testAWaitingWorkerAndAQuietWorkerAreBothReported() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let waiting = try coordinator.newSession(cwd: ws, agent: .codex)
        let waitingTask = try inbox.createTask(from: .claude, to: .codex, prompt: "One", files: [])
        try inbox.markTaskDelivered(taskId: waitingTask.id, sessionId: waiting.id)
        try inbox.markTaskStarted(taskId: waitingTask.id)
        coordinator.store.updateState(id: waiting.id, to: .waitingPermission)

        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        let waitingNotice = try inbox.load().messages.first { $0.prompt.contains(waitingTask.shortId) }
        XCTAssertTrue(waitingNotice?.prompt.contains("waiting on a prompt") ?? false)

        let quiet = try coordinator.newSession(cwd: ws, agent: .cursor)
        let quietTask = try inbox.createTask(from: .claude, to: .cursor, prompt: "Two", files: [])
        try inbox.markTaskDelivered(taskId: quietTask.id, sessionId: quiet.id)
        try inbox.markTaskStarted(taskId: quietTask.id)
        let term = try XCTUnwrap(coordinator.terminals.session(id: quiet.id))
        let running = try await waitUntil { term.isRunning }
        XCTAssertTrue(running)
        coordinator.sampleAgentStates()
        coordinator.store.updateState(id: quiet.id, to: .working)

        clock.advance(16 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertTrue(try inbox.task(id: quietTask.id)?.stuckNotifiedAt != nil)
        let firstQuietNotice = try XCTUnwrap(inbox.load().messages.first { $0.prompt.contains(quietTask.shortId) })
        XCTAssertTrue(firstQuietNotice.prompt.contains("screen has not changed"))
        // The delegator has read it: a queued notice with the same text would absorb the next one.
        try inbox.markMessageDelivered(id: firstQuietNotice.id)

        // The screen moves: the mark clears and a later stall is reported again.
        term.terminalView.feed(text: "Ran 1 shell command\r\n")
        XCTAssertTrue(term.recentOutput(lines: 5).contains("Ran 1 shell command"))
        coordinator.sampleAgentStates()
        coordinator.sampleAgentStates()
        coordinator.store.updateState(id: quiet.id, to: .working)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNil(try inbox.task(id: quietTask.id)?.stuckNotifiedAt, "a task that moves again must be reportable later")

        clock.advance(16 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNotNil(try inbox.task(id: quietTask.id)?.stuckNotifiedAt, "a later stall reports again")
        XCTAssertEqual(try inbox.load().messages.filter {
            $0.prompt.contains(quietTask.shortId) && $0.prompt.contains("looks stuck")
        }.count, 2)
    }

    /// Two tasks reported stuck in the same tick for two different reasons must both be named in
    /// the notification body, not just `reported.first`'s reason.
    @MainActor
    func testTwoTasksStuckForDifferentReasonsInOneTickNameBothInTheNotificationBody() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let neverStartedTask = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])
        coordinator.processPendingMessages(workspacePath: ws)
        let codex = try XCTUnwrap(coordinator.store.sessions.first(where: { $0.agentKind == .codex }))
        coordinator.store.updateState(id: codex.id, to: .ready)
        let ready = try await waitUntil { coordinator.terminals.session(id: codex.id)?.acceptsPaste ?? false }
        XCTAssertTrue(ready, "the mock agent never negotiated bracketed paste")
        // See the comment in testANeverStartedTaskIsReportedOnceToTheDelegatorAndTheUser: the
        // controllable clock must catch up to the real negotiation time or dispatch never delivers.
        clock.set(Date())
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: neverStartedTask.id)?.state, .delivered)

        let waiting = try coordinator.newSession(cwd: ws, agent: .cursor)
        let waitingTask = try inbox.createTask(from: .claude, to: .cursor, prompt: "Two", files: [])
        try inbox.markTaskDelivered(taskId: waitingTask.id, sessionId: waiting.id)
        try inbox.markTaskStarted(taskId: waitingTask.id)
        coordinator.store.updateState(id: waiting.id, to: .waitingPermission)

        clock.advance(11 * 60)
        coordinator.processPendingMessages(workspacePath: ws)

        let stuckDeliveries = sink.deliveries.filter { $0.title.contains("look stuck") }
        XCTAssertEqual(stuckDeliveries.count, 1)
        let body = try XCTUnwrap(stuckDeliveries.first?.body)
        XCTAssertTrue(body.contains("never started"), "must name the never-started task's reason: \(body)")
        XCTAssertTrue(body.contains("waiting on a prompt"), "must name the waiting worker's reason too: \(body)")
    }

    /// A task's notice belongs to the session that delegated it, not to any session of that agent
    /// kind. With no session free to take it, nothing is spawned and the user is told once.
    @MainActor
    func testANoticeGoesToTheDelegatingSessionAndOtherwiseWaits() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let other = try coordinator.newSession(cwd: ws, agent: .claude)
        let delegator = try coordinator.newSession(cwd: ws, agent: .claude)
        for id in [other.id, delegator.id] {
            coordinator.store.updateState(id: id, to: .ready)
            _ = try await waitUntil { coordinator.terminals.session(id: id)?.acceptsPaste ?? false }
        }
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: delegator.id, prompt: "Refactor", files: [])
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "Task \(task.shortId) looks stuck")

        coordinator.processPendingMessages(workspacePath: ws)

        let delegatorTerm = try XCTUnwrap(coordinator.terminals.session(id: delegator.id))
        let otherTerm = try XCTUnwrap(coordinator.terminals.session(id: other.id))
        let landed = try await waitUntil { delegatorTerm.recentOutput(lines: 20).contains(task.shortId) }
        XCTAssertTrue(landed, "the delegating session must receive its task's notice")
        XCTAssertFalse(otherTerm.recentOutput(lines: 20).contains(task.shortId), "another session of the same kind must not")
    }

    /// A worker session in `.error` stopped on an API error or on a usage limit no peer could take
    /// over. Either way the task makes no progress until someone steps in or the limit clears, so
    /// unlike the other stuck reasons it is reported the very next tick rather than after a
    /// threshold — and the notice names both causes, since `.error` alone can't tell them apart.
    @MainActor
    func testATaskOnAnErroredSessionIsReportedImmediately() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        let errored = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: errored.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: errored.id, to: .error)

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNotNil(try inbox.task(id: task.id)?.stuckNotifiedAt)
        let notice = try inbox.load().messages.first { $0.prompt.contains(task.shortId) }
        XCTAssertTrue(notice?.prompt.contains("an error or a usage limit") ?? false, "must name both causes, not just say stuck")
        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("an error or a usage limit") }.count, 1)
    }

    /// A worker linkC stopped at a usage limit is closed once its task is cancelled, so a delegator that
    /// moves the work to another agent is told to cancel the old task rather than leave the worker open.
    /// A worker in `.error` for any other reason is not closed that way, and is not told it would be.
    @MainActor
    func testTheLineForALimitedWorkersTaskSaysCancellingClosesTheWorker() async throws {
        let ws = tempDir.path
        let coordinator = makeCoordinator(sink: RecordingSink(), now: { ControllableClock().now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)

        func stuckLine(limited: Bool, asWorker: Bool = true) throws -> String {
            let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: asWorker)
            let task = try inbox.createTask(
                from: .claude, to: .codex, prompt: "Refactor, limited: \(limited), worker: \(asWorker)", files: [])
            try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
            try inbox.markTaskStarted(taskId: task.id)
            coordinator.store.updateState(id: worker.id, to: .error)
            if limited { coordinator.limitedWorkers.insert(worker.id) }
            coordinator.processPendingMessages(workspacePath: ws)
            return try XCTUnwrap(inbox.load().messages.first { $0.prompt.contains(task.shortId) }).prompt
        }

        XCTAssertTrue(try stuckLine(limited: true).contains("linkC then closes its worker"))
        XCTAssertFalse(try stuckLine(limited: false).contains("closes its worker"))
        XCTAssertFalse(try stuckLine(limited: true, asWorker: false).contains("closes its worker"),
                       "linkC never closes a session the user owns")
    }

    @MainActor
    func testAnUndeliverableNoticeSpawnsNothingAndWarnsTheUserOnce() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "ABCD1234", body: "Task ABCD1234 looks stuck")

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a notice must never spawn a session")
        XCTAssertEqual(try inbox.fetchPending().filter { $0.id == message.id }.count, 1, "it waits instead")
        XCTAssertTrue(sink.deliveries.isEmpty, "not yet — it has only just been queued")

        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("waiting") }.count, 1, "told once, not every tick")
    }

    /// `undeliveredNoticesReported` used to be insert-only: once a notice waited long enough to be
    /// reported, its id sat there forever, even long after the notice itself was delivered — a
    /// slow, permanent leak over the app's lifetime. It must evict the moment the notice is no
    /// longer queued, so a workspace with a healthy inbox tracks nothing at all.
    @MainActor
    func testAnUndeliverableNoticeIsForgottenOnceItFinallyDelivers() async throws {
        let ws = tempDir.path
        let norm = ProjectPath.canonical(ws)
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "ABCD1234", body: "Task ABCD1234 looks stuck")

        coordinator.processPendingMessages(workspacePath: ws)
        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("waiting") }.count, 1)
        XCTAssertTrue(coordinator.undeliveredNoticesReported[norm]?.contains(message.id) ?? false,
                      "the notice must be tracked while it is still stuck")

        let claude = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claude.id, to: .ready)
        let term = try XCTUnwrap(coordinator.terminals.session(id: claude.id))
        let running = try await waitUntil { term.isRunning }
        XCTAssertTrue(running, "the mock agent never started")

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.load().messages.first { $0.id == message.id }?.status, .delivered,
                       "sanity check: the notice must actually have been delivered by this point")

        // The prune reflects the inbox as of the start of a tick, so delivery during this tick is
        // evicted on the next one — same one-tick lag every lock-contention retry in this file
        // already accepts.
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertFalse(coordinator.undeliveredNoticesReported[norm]?.contains(message.id) ?? false,
                       "a delivered notice must be evicted, not remembered forever")
    }

    /// A delegator outside linkC (an agent started in a shell, or in another terminal app) has no session
    /// for its task's notices by design: it follows the task with linkc_get_task. The user is not warned.
    @MainActor
    func testANoticeForADelegatorOutsideLinkCIsNotWarnedAbout() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        // No fromSessionId: the delegator was never a linkC session.
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "Task done")

        coordinator.processPendingMessages(workspacePath: ws)
        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertTrue(sink.deliveries.filter { $0.body.contains("waiting") }.isEmpty)
    }

    /// A delegator that is a linkC session has a session for its task's notices: one that can't land
    /// there is warned about.
    @MainActor
    func testANoticeForADelegatorThatIsALinkCSessionIsWarnedAbout() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "GONE", prompt: "carry", files: [])
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "Task done")

        coordinator.processPendingMessages(workspacePath: ws)
        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("waiting") }.count, 1)
    }

    /// Only the delegator's own notices are exempt: a task's notice to its assignee is warned about even
    /// when the delegator is outside linkC.
    @MainActor
    func testATasksNoticeToItsAssigneeIsWarnedAboutWhenTheDelegatorIsOutsideLinkC() async throws {
        let ws = tempDir.path
        let clock = ControllableClock()
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: { clock.now() })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        _ = try inbox.enqueue(from: .claude, to: .codex, kind: .completion, taskId: task.id, body: "cancelled: stop work on it")

        coordinator.processPendingMessages(workspacePath: ws)
        clock.advance(6 * 60)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(sink.deliveries.filter { $0.body.contains("waiting") }.count, 1)
    }
}
