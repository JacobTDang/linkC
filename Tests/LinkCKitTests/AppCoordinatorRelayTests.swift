import XCTest
import os
import Darwin
@testable import LinkCKit

/// A wall clock a test can move forward instantly instead of sleeping through it. `Sendable`
/// via the lock, not `@unchecked` — the value itself is protected, so a `@Sendable` closure can
/// capture this class without capturing a bare `var`.
private final class ControllableClock: Sendable {
    private let box: OSAllocatedUnfairLock<Date>

    init(_ initial: Date = Date()) {
        box = OSAllocatedUnfairLock(initialState: initial)
    }

    func set(_ date: Date) {
        box.withLock { $0 = date }
    }

    func now() -> Date {
        box.withLock { $0 }
    }
}

final class AppCoordinatorRelayTests: XCTestCase {
    private var tempDir: URL!

    /// The state of a worker that has hit a limit and stopped: its turn is over. A limit banner on
    /// the screen of a session that is still `.working` is held back (see
    /// `testALimitMatchOnAWorkingAssigneeLeavesItsTaskInPlaceAndTellsTheDelegator`), so the tests
    /// that exercise the reroute itself give their worker this state.
    private static let turnOver: SessionState = .finished

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-relay-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private final class RecordingSink: NotificationSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _deliveries: [(id: String, title: String, body: String)] = []
        var deliveries: [(id: String, title: String, body: String)] {
            lock.lock(); defer { lock.unlock() }; return _deliveries
        }
        func deliver(id: String, title: String, body: String) {
            lock.lock(); _deliveries.append((id, title, body)); lock.unlock()
        }
    }

    @MainActor
    private func makeCoordinator(
        sink: NotificationSink = RecordingSink(),
        verifier: any TaskVerifier = VerificationRunner(locking: FreeLocking()),
        models: AgentModelSettings = .seeded,
        deliverySettle: TimeInterval = 0,
        injectionGap: TimeInterval = 0,
        turnEndQuietPeriod: TimeInterval = 0,
        now: @escaping @MainActor @Sendable () -> Date = Date.init,
        agentPathResolver: (@Sendable (AgentKind) -> String?)? = nil,
        userHome: URL? = nil,
        openCodeModels: @escaping AppCoordinator.OpenCodeModelLister = { _ in
            AgentModelSettings.seeded.models[AgentKind.opencode.rawValue]?.values.map { $0 } ?? []
        },
        modelLists: @escaping @MainActor @Sendable () throws -> [AgentKind: AgentModelList] = TestModelLists.none,
        sweepClock: any Clock<Duration> = ContinuousClock(),
        mcpWorkspaces: @escaping @MainActor @Sendable () -> Set<String> = { [] },
        knownProjectsFile: KnownProjectsFile? = nil,
        liveReaders: [AgentKind: any SessionLiveReader] = [:],
        sidebarProjects: @escaping @MainActor @Sendable () -> [String] = { [] },
        git: any GitInspecting = GitClient()
    ) -> AppCoordinator {
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            // Emit the bracketed-paste enable sequence before handing off to `cat`, so
            // `acceptsPaste` flips true through the real SwiftTerm negotiation path — the same
            // way a live agent CLI announces support — instead of the mock always looking unready.
            // `stty -echo` matches how a real CLI's raw-mode input loop behaves: without it the
            // pty's own kernel echo doubles every injected frame (once from the kernel, once from
            // `cat`'s own copy-through), which a real agent never exhibits.
            let scriptContent = "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n"
            try? scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = (try? FileManager.default.attributesOfItem(atPath: scriptURL.path)) ?? [:]
            attrs[.posixPermissions] = 0o755
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }

        let settingsDir = tempDir.appendingPathComponent("settings")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: scriptURL.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            // nil means "use the mock agent script for every kind", matching today's default;
            // a test overrides it (e.g. to simulate a missing executable) by passing its own.
            agentPathResolver: agentPathResolver ?? { _ in scriptURL.path },
            userHome: userHome,
            verifier: verifier,
            modelSettings: { models },
            modelLists: modelLists,
            // The mock negotiates paste almost immediately, but a 2s settle margin would still
            // make every dispatch test wait for real. Zero by default; a settle test overrides
            // both this and `now` to prove the threshold without sleeping through it.
            deliverySettle: deliverySettle,
            injectionGap: injectionGap,
            turnEndQuietPeriod: turnEndQuietPeriod,
            now: now,
            sweepClock: sweepClock,
            mcpWorkspaces: mcpWorkspaces,
            knownProjectsFile: knownProjectsFile,
            liveReaders: liveReaders,
            sidebarProjects: sidebarProjects,
            openCodeModels: openCodeModels,
            git: git,
            isWatching: { _ in false }
        )
    }

    @MainActor
    private func waitUntil(_ predicate: @MainActor () -> Bool, iterations: Int = TestWait.polls) async throws -> Bool {
        for _ in 0..<iterations {
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    /// A mock agent that never negotiates paste has no readiness to wait for, so it touches `raw` once `stty` has put
    /// its terminal in raw mode. Text typed before that is cooked by the line discipline: a return reaches the
    /// capture as a newline. A test that checks what was typed must not dispatch until then.
    @MainActor
    private func waitForRawTerminal(_ raw: URL) async throws {
        let ready = try await waitUntil { FileManager.default.fileExists(atPath: raw.path) }
        XCTAssertTrue(ready, "the mock agent never put its terminal in raw mode")
    }

    /// The mock agent negotiates bracketed paste asynchronously: the shell writes the enable
    /// sequence and SwiftTerm's PTY reader parses it off-thread, so a session is never
    /// paste-ready in the same tick it is spawned. A test that expects synchronous delivery
    /// must wait for this exactly as the relay itself now does.
    @MainActor
    private func waitForPasteReady(_ coordinator: AppCoordinator, sessionId: String) async throws {
        let ready = try await waitUntil {
            coordinator.terminals.session(id: sessionId)?.acceptsPaste ?? false
        }
        XCTAssertTrue(ready, "mock agent session \(sessionId) never negotiated bracketed paste")
    }

    @MainActor
    func testTwoNoticesForOneSessionGoOutAsOneInjection() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator(injectionGap: 2)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let first = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "turn ended without a report")
        let second = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)")
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(600))
        let received = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertEqual(received, "\u{1b}[200~" + first.prompt + "\n" + second.prompt + "\u{1b}[201~\r", "both notices must be one paste and one Return")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt, second.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A completion that carries a report is several lines, but still one message: two of them for one
    /// session go out as one paste, joined by a newline, and each stays one entry in the echo history.
    @MainActor
    func testTwoCompletionsWithReportsForOneSessionStillGoOutAsOnePasteOfTwoMessages() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator(injectionGap: 2)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let first = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                      report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite: 12 passed."))
        let second = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "failed — worker reported failure",
                                       report: TaskReport(status: "failed", summary: "Could not reproduce."))
        XCTAssertEqual(first.prompt, "[linkC task \(task.shortId)] done (unverified)\n<report from=\"codex\">\nFixed the parser.\nRan the suite: 12 passed.\n</report>")

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(600))

        let received = try String(contentsOf: capture, encoding: .utf8)
        XCTAssertEqual(received, "\u{1b}[200~" + first.prompt + "\n" + second.prompt + "\u{1b}[201~\r", "both messages must be one paste and one Return")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt, second.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// An agent that has not negotiated bracketed paste would take a multi-line message as raw lines, each one
    /// submitted (or, in Claude, the Return swallowed). So a message of several lines waits, queued, until
    /// the session accepts paste, as a task's brief does, and then goes out as one paste.
    @MainActor
    func testAMultiLineMessageWaitsQueuedUntilTheSessionAcceptsPaste() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let negotiate = tempDir.appendingPathComponent("negotiate-now")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nwhile [ ! -f '\(negotiate.path)' ]; do sleep 0.05; done\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                        report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite: 12 passed."))
        XCTAssertTrue(message.prompt.contains("\n"))

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertFalse(coordinator.terminals.session(id: session.id)?.acceptsPaste ?? true, "the mock agent has not negotiated paste yet")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id], "held, not marked delivered, so a later pass retries it")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [])

        try Data().write(to: negotiate)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(600))

        XCTAssertEqual(try String(contentsOf: capture, encoding: .utf8), "\u{1b}[200~" + message.prompt + "\u{1b}[201~\r")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [message.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A message of one line goes as typed text and needs no paste, so it is not held; a second message behind it
    /// would make the batch two lines, which this session cannot take as one paste, so the first goes alone and the
    /// second goes in a pass of its own.
    @MainActor
    func testASingleLineMessageNeedsNoPasteButASecondOneBehindItWaitsForIt() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let negotiate = tempDir.appendingPathComponent("negotiate-now")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nwhile [ ! -f '\(negotiate.path)' ]; do sleep 0.05; done\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        // The tee that takes the input only starts once the flag is there; what is typed before it waits in the pty.
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let first = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "turn ended without a report")
        let second = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)")

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt], "one line needs no paste")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [second.id], "two lines would be raw, so the second goes in the next pass")

        try Data().write(to: negotiate)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt, second.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A held message is told to the user once, as any message that cannot land is, after it has waited five minutes. The
    /// notice names what holds it. A message that long in the queue means the session was not idle for the whole of
    /// the paste wait (see `testAHeldMessageIsTypedAsOneLine...`), so it was busy, or went idle and busy again.
    @MainActor
    func testAMessageHeldForPasteIsReportedToTheUserOnceAfterFiveMinutes() async throws {
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nexec /bin/cat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let start = Date()
        let clock = ControllableClock(start)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                        report: TaskReport(status: "done", summary: "Fixed.\nRan the suite."))

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertTrue(sink.deliveries.isEmpty, "not yet: the message has not waited five minutes")
        var aged = try inbox.load()
        aged.messages = aged.messages.map { $0.with(createdAt: start.addingTimeInterval(-6 * 60)) }
        try inbox.saveRaw(aged)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)

        let told = sink.deliveries.filter { $0.title == "linkC: Claude Code has not seen a notice" }
        XCTAssertEqual(told.map(\.body),
                       ["A multi-line message has been waiting 5m. Claude Code has not turned on bracketed paste, so linkC cannot paste it."])
        XCTAssertEqual(sink.deliveries.count, 1, "and nothing else")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id], "still queued: the session has not been idle for the paste wait")
    }

    /// A message behind a held multi-line one keeps its place behind it, a one-line message included: it goes
    /// out with it, in order, as one paste, once the session accepts paste.
    @MainActor
    func testAOneLineMessageBehindAHeldMultiLineOneWaitsForItAndGoesAfterIt() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let negotiate = tempDir.appendingPathComponent("negotiate-now")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nwhile [ ! -f '\(negotiate.path)' ]; do sleep 0.05; done\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let multi = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                      report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite."))
        let oneLine = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "turn ended without a report")
        XCTAssertFalse(oneLine.prompt.contains("\n"))

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [multi.id, oneLine.id], "the one-line message does not pass the held one")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [])

        try Data().write(to: negotiate)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(600))

        XCTAssertEqual(try String(contentsOf: capture, encoding: .utf8),
                       "\u{1b}[200~" + multi.prompt + "\n" + oneLine.prompt + "\u{1b}[201~\r", "in order, as one paste")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [multi.prompt, oneLine.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A command is typed alone and means the same wherever it stands in the queue, so a message held for paste
    /// does not hold it: it passes. What is behind the held message, a one-line message included, still waits.
    @MainActor
    func testACommandBehindAHeldMultiLineMessagePassesItWhileTheMessageWaits() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let raw = tempDir.appendingPathComponent("terminal-is-raw")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\ntouch '\(raw.path)'\nexec /usr/bin/tee '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        try await waitForRawTerminal(raw)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let held = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                     report: TaskReport(status: "done", summary: "Fixed.\nRan the suite."))
        let oneLine = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "turn ended without a report")
        let command = try inbox.enqueue(from: .claude, to: .claude, kind: .command, body: "/compact")

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)

        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), ["/compact"], "the command went, alone")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [held.id, oneLine.id], "the messages ahead of it are still queued, in order")
        let typed = try await waitUntil { (try? String(contentsOf: capture, encoding: .utf8)) == "/compact\r" }
        XCTAssertTrue(typed, "the session was typed exactly the command")
        XCTAssertEqual(try inbox.load().messages.first { $0.id == command.id }?.status, .delivered)
    }

    /// The wait for paste is bounded. A session that has sat idle for `pasteNegotiationTimeout` without ever turning on
    /// bracketed paste never will, so a message held for it is then typed as one line: every run of newlines becomes
    /// one space and nothing else changes. Never before the bound, and the messages behind it keep their order.
    @MainActor
    func testAHeldMessageIsTypedAsOneLineOnceTheSessionHasBeenIdleForThePasteWaitAndTheOnesBehindItKeepTheirOrder() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let raw = tempDir.appendingPathComponent("terminal-is-raw")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\ntouch '\(raw.path)'\nexec /usr/bin/tee '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let start = Date()
        let clock = ControllableClock(start)
        let coordinator = makeCoordinator(now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        try await waitForRawTerminal(raw)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let first = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                      report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite."))
        let second = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "turn ended without a report")
        let third = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "Hi.", context: "Background.")
        let all = [first.id, second.id, third.id]
        let flatFirst = "[linkC task \(task.shortId)] done (unverified) <report from=\"codex\"> Fixed the parser. Ran the suite. </report>"
        let flatThird = "[Peer Note from Codex] <context> Background. </context> <message> Hi. </message>"
        XCTAssertEqual(third.prompt, "[Peer Note from Codex]\n<context>\nBackground.\n</context>\n\n<message>\nHi.\n</message>")

        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        clock.set(start.addingTimeInterval(AppCoordinator.pasteNegotiationTimeout - 1))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [], "nothing before the paste wait is over")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), all)

        clock.set(start.addingTimeInterval(AppCoordinator.pasteNegotiationTimeout + 5))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [flatFirst], "the first, as one line")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [second.id, third.id], "marked delivered as any message is")
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [flatFirst, second.prompt], "the one-line message, as it is")
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [flatFirst, second.prompt, flatThird],
                       "a blank line between blocks is one space too")
        XCTAssertTrue(try inbox.fetchPending().isEmpty)

        let expected = flatFirst + "\r" + second.prompt + "\r" + flatThird + "\r"
        let typed = try await waitUntil({ (try? String(contentsOf: capture, encoding: .utf8)) == expected })
        XCTAssertTrue(typed, "typed as lines, never as a paste: \((try? String(contentsOf: capture, encoding: .utf8)) ?? "nothing")")
    }

    /// Only a session that never turned paste on is given up on: one that did is waited for until it has been ready
    /// for the settle margin, however long it was idle before, and the message then goes whole as a paste.
    @MainActor
    func testAHeldMessageIsNotFlattenedForASessionThatHasNegotiatedPaste() async throws {
        let capture = tempDir.appendingPathComponent("received-input")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nprintf '\\033[?2004h'\nexec /usr/bin/tee '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let start = Date()
        let clock = ControllableClock(start)
        let settle: TimeInterval = 1_000
        let coordinator = makeCoordinator(deliverySettle: settle, now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: session.id, prompt: "work", files: [])
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done (unverified)",
                                        report: TaskReport(status: "done", summary: "Fixed.\nRan the suite."))

        // Past the paste wait, but the session accepts paste and has not yet been ready for the settle margin.
        clock.set(start.addingTimeInterval(AppCoordinator.pasteNegotiationTimeout + 5))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [], "an agent that takes paste is waited for, not flattened")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id])

        clock.set(start.addingTimeInterval(settle + 5))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [message.prompt], "settled: pasted whole")
        let pasted = try await waitUntil { (try? String(contentsOf: capture, encoding: .utf8)) == "\u{1b}[200~" + message.prompt + "\u{1b}[201~\r" }
        XCTAssertTrue(pasted)
    }

    @MainActor
    func testATaskBriefAndAMessageForOneSessionNeverLandTogether() async throws {
        let clock = ControllableClock()
        let coordinator = makeCoordinator(injectionGap: 2, now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        clock.set(Date())
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "work", files: [])
        let message = try inbox.enqueue(from: .claude, to: .codex, kind: .completion, taskId: task.id, body: "done (unverified)")
        coordinator.dispatchTasks(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered)
        // A quick idle hook must not bypass the gap following the brief.
        coordinator.store.updateState(id: session.id, to: .ready)
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id])
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id).count, 1)
        clock.set(clock.now().addingTimeInterval(2))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id).last, message.prompt)
        // Reported, so the session is free for the next task (a worker holding an unreported task gets none).
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))
        let nextTask = try inbox.createTask(from: .claude, to: .codex, prompt: "next work", files: [])
        coordinator.dispatchTasks(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: nextTask.id)?.state, .queued)
        clock.set(clock.now().addingTimeInterval(2))
        coordinator.dispatchTasks(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: nextTask.id)?.state, .delivered)
    }

    @MainActor
    func testACommandIsNeverBatched() async throws {
        let clock = ControllableClock()
        let coordinator = makeCoordinator(injectionGap: 2, now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .agy)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        clock.set(Date())
        coordinator.store.updateState(id: session.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let first = try inbox.enqueue(from: .claude, to: .agy, kind: .peerNote, body: "first")
        let command = try inbox.enqueue(from: .agy, to: .agy, kind: .command, body: "/model gemini-4-hydrogen-low")
        let last = try inbox.enqueue(from: .claude, to: .agy, kind: .peerNote, body: "last")
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt])
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [command.id, last.id])
        clock.set(clock.now().addingTimeInterval(2))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt, command.prompt])
        XCTAssertEqual(coordinator.store.session(id: session.id)?.modelTier, .light)
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [last.id])
        clock.set(clock.now().addingTimeInterval(2))
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: session.id), [first.prompt, command.prompt, last.prompt])
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    /// A coordinator whose `.claude` agent is a mock script that negotiates bracketed paste and
    /// immediately prints `banner` before handing off to `cat` — for tests that must prove a limit
    /// is read from the agent's own output, not from text linkC typed into the terminal. `claudePath`
    /// (not `agentPathResolver`) is what a `.claude` session launches through, so this builds the
    /// coordinator directly rather than through `makeCoordinator`. Non-claude agent kinds still
    /// resolve to the same plain mock agent script `makeCoordinator` uses.
    @MainActor
    private func makeLimitedClaudeCoordinator(
        banner: String,
        verifier: any TaskVerifier = VerificationRunner(locking: FreeLocking())
    ) throws -> AppCoordinator {
        let bannerScript = tempDir.appendingPathComponent("limited_claude_agent_\(UUID().uuidString).sh")
        try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nprintf '\(banner)\\r\\n'\nexec /bin/cat\n"
            .write(to: bannerScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bannerScript.path)

        let plainScript = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: plainScript.path) {
            try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n"
                .write(to: plainScript, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plainScript.path)
        }

        let settingsDir = tempDir.appendingPathComponent("settings_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: RecordingSink(), now: { Date() }),
            claudePath: bannerScript.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest_\(UUID().uuidString)"),
            agentPathResolver: { _ in plainScript.path },
            verifier: verifier,
            modelLists: TestModelLists.none,
            isWatching: { _ in false }
        )
    }

    // MARK: - Test Cases

    /// The worker started for a task gets that task's context and output format in its memo. A newer open task
    /// with other fields is in the folder, so the memo cannot be right by reading the newest task instead.
    @MainActor
    func testAWorkerStartedForATaskGetsThatTasksContextAndOutputFormatInItsMemo() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor database migrations", files: [],
                                 context: "The migrations live in db/migrations.", outputFormat: "List the files you changed.")
        let newer = try inbox.createTask(from: .claude, to: .agy, prompt: "Review the router", files: [],
                                         context: "Other background.", outputFormat: "Other format.")
        try inbox.markTaskDelivered(taskId: newer.id, sessionId: "elsewhere")
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.sessions.first { $0.agentKind == .codex && $0.isWorker }, "a worker was started for the task")
        let memo = try String(contentsOf: URL(fileURLWithPath: ws).appendingPathComponent(".linkc/HANDOFF.md"), encoding: .utf8)
        XCTAssertTrue(memo.contains("## Goal\nRefactor database migrations\n\n## Context\nThe migrations live in db/migrations.\n\n## Output format\nList the files you changed.\n\n## Git Status Summary"), memo)
        XCTAssertFalse(memo.contains("Other"), memo)
    }

    /// Test 1: A queued task auto-spawns the assignee but waits for it to come up before injecting.
    /// A CLI needs seconds to reach its prompt; a frame typed into a booting TUI is lost, and the
    /// worker never sees the task.
    @MainActor
    func testQueuedTaskSpawnsAssigneeAndWaitsForItToBeReadyBeforeDelivering() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor database migrations", files: ["db/migrations.sql"])

        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        coordinator.processPendingMessages(workspacePath: ws)

        guard let codexSession = coordinator.store.sessions.first(where: { $0.agentKind == .codex }) else {
            return XCTFail("Expected codex session to be auto-spawned")
        }
        XCTAssertEqual(codexSession.state, .starting, "A freshly spawned session is not ready to receive input")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued, "Nothing may be injected until the agent is up")

        let term = coordinator.terminals.session(id: codexSession.id)
        XCTAssertFalse((term?.recentOutput(lines: 20) ?? "").contains("[linkC task \(task.shortId)"), "No frame may reach a booting TUI")

        coordinator.store.updateState(id: codexSession.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: codexSession.id)
        coordinator.processPendingMessages(workspacePath: ws)

        let delivered = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(delivered.state, .delivered)
        XCTAssertEqual(delivered.assigneeSessionId, codexSession.id)
        XCTAssertNotNil(delivered.deliveredAt)

        let echoed = try await waitUntil {
            let out = term?.recentOutput(lines: 20) ?? ""
            // Substrings kept short: the PTY may wrap long lines at the terminal width.
            return out.contains("[linkC task \(task.shortId)")
                && out.contains("Refactor database migrations")
                && out.contains("linkc_start_task")
        }
        XCTAssertTrue(echoed, "Expected framed brief in terminal")

        // Second tick must not redeliver
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered)
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 1)
    }

    /// Test 1a: Auto-spawning an assignee happens in the background — the terminal the user is
    /// looking at stays selected, so the panel is not raised over their work.
    @MainActor
    func testQueuedTaskSpawnsAssigneeWithoutSwitchingTheSelectedTerminal() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Refactor database migrations", files: [])

        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        coordinator.terminals.makeSession(id: "VIEWED", cwd: ws, title: "viewed", agentKind: .claude)

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNotNil(coordinator.store.sessions.first(where: { $0.agentKind == .codex }), "Expected codex session to be auto-spawned")
        XCTAssertEqual(coordinator.terminals.selectedId, "VIEWED", "an auto-spawned assignee must not take over the screen")
    }

    /// Test 1c: Codex and agy open an untrusted folder on a trust dialog. It has no spinner, so it
    /// read as an idle session and the relay typed the brief into the dialog. While the dialog is
    /// up the session needs the user and holds deliveries; answering it makes the session ready.
    @MainActor
    func testATrustDialogHoldsTheSessionAsNeedingYouUntilItIsAnswered() async throws {
        let ws = tempDir.path
        // Codex's dialog as captured with the app's launch flags; Enter clears it to the input box.
        let script = tempDir.appendingPathComponent("trust_dialog_agent.sh")
        try """
        #!/bin/sh
        stty -echo 2>/dev/null
        printf '\\033[?2004h'
        printf '  Do you trust the contents of this directory? Working with untrusted contents comes with higher\\r\\n'
        printf '› 1. Yes, continue\\r\\n  2. No, quit\\r\\n\\r\\n  Press enter to continue\\r\\n'
        read answer
        printf '\\033[2J\\033[H› Ask Codex to do anything\\r\\n'
        exec /bin/cat
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, agentPathResolver: { _ in script.path })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        let term = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        let dialogShown = try await waitUntil { term.recentOutput(lines: 10).contains("Do you trust the contents") }
        XCTAssertTrue(dialogShown, "the mock never drew its trust dialog")
        try await waitForPasteReady(coordinator, sessionId: session.id)
        // A real Codex process is found in the process tree and promoted to ready; the mock is not.
        coordinator.store.updateState(id: session.id, to: .ready)
        let task = try InboxStore(workspaceRoot: ws).createTask(from: .claude, to: .codex, prompt: "Refactor database migrations", files: [])

        coordinator.sampleAgentStates()

        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .waitingPermission)
        XCTAssertEqual(try InboxStore(workspaceRoot: ws).task(id: task.id)?.state, .queued, "a brief must never be typed into a trust dialog")
        XCTAssertTrue(sink.deliveries.contains { $0.body.contains("needs permission") }, "the user must be told the session is waiting on them")

        term.sendInput("\r")
        let answered = try await waitUntil {
            let screen = term.recentOutput(lines: 10)
            return screen.contains("Ask Codex") && !screen.contains("Do you trust the contents")
        }
        XCTAssertTrue(answered, "the mock never cleared its trust dialog")

        coordinator.sampleAgentStates()

        // Answered, the session is idle again, so the same tick hands it the queued brief.
        XCTAssertEqual(try InboxStore(workspaceRoot: ws).task(id: task.id)?.state, .delivered, "an answered dialog must hand the session back to the relay")
        XCTAssertNotEqual(coordinator.store.session(id: session.id)?.state, .waitingPermission)
    }

    /// Test 1a2: Codex and agy open a folder they have not seen on a trust dialog, so linkC trusts the
    /// launch folder first, as it already does for Claude. Only when given a home to write to: the
    /// default is none, so no test ever touches the developer's real config files.
    @MainActor
    func testLaunchingCodexAndAgyPreApprovesTheFolder() throws {
        let ws = tempDir.path
        let home = tempDir.appendingPathComponent("home")
        let coordinator = makeCoordinator(userHome: home)
        defer { coordinator.shutdown() }

        _ = try coordinator.newSession(cwd: ws, agent: .codex)
        _ = try coordinator.newSession(cwd: ws, agent: .agy)

        let norm = (ws as NSString).standardizingPath
        let toml = try String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        XCTAssertTrue(toml.contains("[projects.\"\(norm)\"]\ntrust_level = \"trusted\""))
        let settings = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        XCTAssertEqual(json["trustedWorkspaces"] as? [String], [norm])
    }

    /// Test 1a3: The default agent's folder trust goes to the given home too — and with no home given,
    /// linkC writes nothing to real config. The suite used to add every test folder to the
    /// developer's own ~/.claude.json, over ten thousand of them.
    @MainActor
    func testDefaultAgentTrustGoesToTheGivenHomeAndNeverToTheRealOne() throws {
        let ws = tempDir.path
        let home = tempDir.appendingPathComponent("home")
        let withHome = makeCoordinator(userHome: home)
        defer { withHome.shutdown() }
        _ = try withHome.newSession(cwd: ws, agent: .claude)
        let written = try Data(contentsOf: home.appendingPathComponent(".claude.json"))
        let projects = try XCTUnwrap((try JSONSerialization.jsonObject(with: written) as? [String: Any])?["projects"] as? [String: Any])
        XCTAssertNotNil(projects[(ws as NSString).standardizingPath], "given a home, the folder is trusted there")

        let unhomed = tempDir.appendingPathComponent("unhomed-workspace").path
        try FileManager.default.createDirectory(atPath: unhomed, withIntermediateDirectories: true)
        let bare = makeCoordinator()
        defer { bare.shutdown() }
        _ = try bare.newSession(cwd: unhomed, agent: .claude)
        let real = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        if let data = try? Data(contentsOf: real) {
            XCTAssertFalse(
                String(decoding: data, as: UTF8.self).contains((unhomed as NSString).standardizingPath),
                "a coordinator with no home must never write the real ~/.claude.json"
            )
        }
    }

    /// Test 1a4: Registering linkC's MCP server rewrites every agent's real config, so it only happens
    /// when the coordinator is given a home. `start()` in a test used to rewrite them on every run.
    @MainActor
    func testStartRegistersTheServerOnlyInTheGivenHome() throws {
        let home = tempDir.appendingPathComponent("home")
        let withHome = makeCoordinator(userHome: home)
        try withHome.start()
        withHome.shutdown()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: home.appendingPathComponent(".cursor/mcp.json").path),
            "given a home, start registers the server there"
        )

        let real = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cursor/mcp.json")
        let before = (try? FileManager.default.attributesOfItem(atPath: real.path))?[.modificationDate] as? Date
        let bare = makeCoordinator()
        try bare.start()
        bare.shutdown()
        let after = (try? FileManager.default.attributesOfItem(atPath: real.path))?[.modificationDate] as? Date
        XCTAssertEqual(before, after, "a coordinator with no home must never rewrite the real MCP configs")
    }

    /// Test 1b: A task is never handed back to the session that delegated it. That session is the
    /// delegator's own terminal — it is mid-turn, and the frame lands in its composer unsent.
    @MainActor
    func testTaskIsNeverDeliveredToTheDelegatorsOwnSession() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let delegator = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: delegator.id, to: .ready)

        let task = try inbox.createTask(from: .codex, to: .codex, fromSessionId: delegator.id, prompt: "Summarize the failing spec", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued, "The delegator's own session must not be its own assignee")

        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: peer.id)
        coordinator.processPendingMessages(workspacePath: ws)

        let delivered = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(delivered.state, .delivered)
        XCTAssertEqual(delivered.assigneeSessionId, peer.id)
    }

    /// Test 2: A busy session of the agent does not hold the task back: another worker of that agent
    /// starts, and the task goes to it alone once it is ready.
    @MainActor
    func testABusySessionOfTheAgentStartsAnotherWorkerAndOnlyThatOneReceivesTheTask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let busy = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: busy.id, to: .working)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Analyze test coverage", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
        let worker = try XCTUnwrap(coordinator.store.sessions.first { $0.agentKind == .codex && $0.id != busy.id },
                                   "a task for a busy agent starts another worker of it")
        XCTAssertTrue(worker.isWorker)

        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)
        coordinator.processPendingMessages(workspacePath: ws)

        let t = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(t.state, .delivered)
        XCTAssertEqual(t.assigneeSessionId, worker.id)
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 2)
    }

    /// Tasks for one agent run side by side: an idle session takes one, each of the rest starts its
    /// own worker, a pass while those boot starts no more, and each task reaches a different worker.
    @MainActor
    func testTasksForOneAgentRunInParallelWorkersOnePerTask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let busy = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: busy.id, to: .working)
        let idle = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: idle.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: idle.id)
        let tasks = try (1...3).map { try inbox.createTask(from: .claude, to: .codex, prompt: "Part \($0)", files: []) }

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: tasks[0].id)?.assigneeSessionId, idle.id, "the idle session takes the first task")
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 3, "one worker starts per pass")

        coordinator.processPendingMessages(workspacePath: ws)
        let started = coordinator.store.sessions.filter { $0.agentKind == .codex && $0.id != busy.id && $0.id != idle.id }
        XCTAssertEqual(started.count, 2, "each of the other two tasks has its own worker")

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 4,
                       "workers still starting are counted as taken, so no more start")

        for worker in started {
            coordinator.store.updateState(id: worker.id, to: .ready)
            try await waitForPasteReady(coordinator, sessionId: worker.id)
        }
        coordinator.processPendingMessages(workspacePath: ws)

        let assignees = try tasks.dropFirst().map { try XCTUnwrap(inbox.task(id: $0.id)?.assigneeSessionId) }
        XCTAssertEqual(Set(assignees), Set(started.map(\.id)), "each remaining task reaches a different new worker")
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 4)
    }

    /// A worker held at a prompt before it holds any task (a trust dialog at boot) is waited for, pass
    /// after pass: a worker started past it would stop at the same prompt.
    @MainActor
    func testAWorkerHeldAtADialogBeforeItsTaskIsWaitedForAndNoMoreStart() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Behind a dialog", files: [])
        coordinator.processPendingMessages(workspacePath: ws)
        let worker = try XCTUnwrap(coordinator.store.sessions.first { $0.agentKind == .codex })
        coordinator.store.updateState(id: worker.id, to: .waitingPermission)

        for _ in 0..<3 { coordinator.processPendingMessages(workspacePath: ws) }

        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 1)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
    }

    /// A rate-limited session that could carry the task pauses its agent: no fresh worker is started
    /// into the cooldown.
    @MainActor
    func testARateLimitedSessionHoldsNewTasksForItsAgentBack() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let limited = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: limited.id, to: .error)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "During a cooldown", files: [])

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 1)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
    }

    /// A worker that went idle without reporting its task is not handed another: the brief would land
    /// on top of whatever it is waiting on. The new task gets a worker of its own.
    @MainActor
    func testAWorkerIdleWithAnUnreportedTaskIsNotHandedAnother() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let first = try inbox.createTask(from: .claude, to: .codex, prompt: "First", files: [])
        coordinator.processPendingMessages(workspacePath: ws)
        let worker = try XCTUnwrap(coordinator.store.sessions.first { $0.agentKind == .codex })
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: first.id)?.state, .delivered)

        coordinator.store.updateState(id: worker.id, to: .waitingIdle)
        let second = try inbox.createTask(from: .claude, to: .codex, prompt: "Second", files: [])
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: second.id)?.state, .queued)
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .codex }.count, 2,
                       "the second task starts its own worker")
    }

    /// A message addressed to one worker reaches that worker, not the first session of its agent.
    @MainActor
    func testAMessageForOneWorkerReachesThatWorkerNotTheFirstOfItsAgent() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let first = try coordinator.newSession(cwd: ws, agent: .codex)
        let second = try coordinator.newSession(cwd: ws, agent: .codex)
        for session in [first, second] {
            coordinator.store.updateState(id: session.id, to: .ready)
            try await waitForPasteReady(coordinator, sessionId: session.id)
        }

        let message = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: second.id, body: "cover the edge case")
        coordinator.dispatchMessages(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: second.id), [message.prompt])
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: first.id).isEmpty)
    }

    /// A message whose worker has ended fails, says so, and never goes to another session of its agent.
    @MainActor
    func testAMessageWhoseWorkerEndedFailsAndGoesToNoOtherSession() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }
        let other = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: other.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: other.id)
        let ended = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: ended.id, to: .ended)

        let toEnded = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: ended.id, body: "too late")
        let toGone = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: "NO-SUCH-SESSION", body: "gone")
        let otherFolder = tempDir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let elsewhere = try coordinator.newSession(cwd: otherFolder.path, agent: .codex)
        let toElsewhere = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: elsewhere.id, body: "moved")
        coordinator.dispatchMessages(workspacePath: ws, inboxStore: inbox)

        let messages = try inbox.load().messages
        XCTAssertEqual(messages.first { $0.id == toEnded.id }?.status, .failed)
        XCTAssertEqual(messages.first { $0.id == toGone.id }?.status, .failed)
        XCTAssertEqual(messages.first { $0.id == toElsewhere.id }?.status, .failed, "a session in another folder is not this folder's worker")
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: other.id).isEmpty, "never handed to another Codex")
        XCTAssertTrue(sink.deliveries.contains { $0.title.contains("not delivered") }, "the user is told")
    }

    /// Test 2b: Notices are never injected; completions and peer notes are injected once.
    @MainActor
    func testNoticesAreNeverInjectedButCompletionsAre() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let claude = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claude.id, to: .ready)

        let notice = try inbox.enqueue(from: .codex, to: .claude, kind: .notice, body: "Codex is rate limited")
        let echo = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-0000", body: "done by Codex — shipped")

        coordinator.processPendingMessages(workspacePath: ws)

        let loaded = try inbox.load()
        XCTAssertEqual(loaded.messages.first { $0.id == notice.id }?.status, .delivered)
        XCTAssertEqual(loaded.messages.first { $0.id == echo.id }?.status, .delivered)

        let out = try await waitUntil {
            coordinator.terminals.session(id: claude.id)?.recentOutput(lines: 20).contains("[linkC task abcdef12] done by Codex") ?? false
        }
        XCTAssertTrue(out)
        let noticeLeaked = coordinator.terminals.session(id: claude.id)?.recentOutput(lines: 20).contains("rate limited") ?? false
        XCTAssertFalse(noticeLeaked, "notice text must never reach a terminal")
    }

    /// Test 2c: Expiry rules — stale queue and dead assignee.
    @MainActor
    func testExpireTasksForStaleQueueAndDeadAssignee() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        // Stale queue
        let ws2 = tempDir.appendingPathComponent("ws2").path
        let inbox2 = InboxStore(workspaceRoot: ws2)
        let t2 = try inbox2.createTask(from: .claude, to: .codex, prompt: "stale", files: [])
        var seeded = try inbox2.load()
        seeded.tasks[0] = TaskRecord(
            id: t2.id, fromAgent: .claude, toAgent: .codex, prompt: "stale", state: .queued,
            createdAt: Date().addingTimeInterval(-61 * 60)
        )
        try inbox2.saveRaw(seeded)
        coordinator.processPendingMessages(workspacePath: ws2)
        let stale = try XCTUnwrap(inbox2.task(id: t2.id))
        XCTAssertEqual(stale.state, .expired)
        XCTAssertEqual(stale.cancelReason, "undelivered for 60m")
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "expired task must not spawn an assignee")

        // Dead assignee
        let ws3 = tempDir.appendingPathComponent("ws3").path
        try FileManager.default.createDirectory(atPath: ws3, withIntermediateDirectories: true)
        let inbox3 = InboxStore(workspaceRoot: ws3)
        let t3 = try inbox3.createTask(from: .claude, to: .codex, prompt: "started then died", files: [])
        try inbox3.markTaskDelivered(taskId: t3.id, sessionId: "no-such-session")
        try inbox3.markTaskStarted(taskId: t3.id)
        coordinator.processPendingMessages(workspacePath: ws3)
        let dead = try XCTUnwrap(inbox3.task(id: t3.id))
        XCTAssertEqual(dead.state, .failed)
        XCTAssertEqual(dead.cancelReason, "assignee session ended before reporting")
        let echo = try XCTUnwrap(inbox3.load().messages.first { $0.taskId == t3.id })
        XCTAssertEqual(echo.kind, .completion)
        XCTAssertEqual(echo.toAgent, .claude)
        XCTAssertTrue(echo.prompt.contains("failed"))
    }

    /// dispatchTasks never even looks at a workspace's queue while a verification owns that
    /// checkout for a different task — so "undelivered for 60m" would be untrue for a task that
    /// sat behind a held checkout the whole time, as opposed to one nobody could ever deliver.
    @MainActor
    func testAQueuedTaskThatExpiredWhileHeldForAVerificationSaysSo() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "stuck behind a run", files: [])
        var seeded = try inbox.load()
        seeded.tasks[0] = TaskRecord(
            id: task.id, fromAgent: .claude, toAgent: .codex, prompt: "stuck behind a run", state: .queued,
            createdAt: Date().addingTimeInterval(-61 * 60)
        )
        try inbox.saveRaw(seeded)

        // A different task's verification has owned this workspace's checkout the whole time.
        coordinator.verificationsInFlight[ws] = "some-other-task-id"
        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)

        let expired = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(expired.state, .expired)
        XCTAssertEqual(expired.cancelReason, "undelivered for 60m — held back by a verification in this workspace",
                        "the true reason is that dispatchTasks never even looked, not that no session was available")
    }

    @MainActor
    func testExpireTasksDoesNotEchoWhenTransitionAlreadyTerminal() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let assignee = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "race completion", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: assignee.id)
        let staleOpenRecord = try XCTUnwrap(inbox.task(id: task.id))
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "completed by another process"))
        try inbox.acceptUnverified(taskId: task.id)
        coordinator.store.updateState(id: assignee.id, to: .ended)

        // Preserve the stale delivered snapshot that expireTasks could have read immediately
        // before the other process completed the authoritative record.
        var seeded = try inbox.load()
        seeded.tasks.append(staleOpenRecord)
        try inbox.saveRaw(seeded)

        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .done)
        let falseEcho = try inbox.load().messages.first {
            $0.kind == .completion
                && $0.taskId == task.id
                && $0.prompt.contains("assignee session ended")
        }
        XCTAssertNil(falseEcho)
    }

    @MainActor
    func testDispatchTasksMarksDeliveredAndInjectsFrame() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let assignee = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: assignee.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: assignee.id)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "ordering guard", files: [])

        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered)
        let injected = try await waitUntil {
            coordinator.terminals.session(id: assignee.id)?
                .recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)") ?? false
        }
        XCTAssertTrue(injected, "Expected the framed task after it was marked delivered")
    }

    /// The brief asks for `linkc exclusive` only where it can be done: in a git repository. A worker works in
    /// the folder its task came to, so that folder decides.
    @MainActor
    func testTheBriefAsksForExclusiveRunsOnlyOfAWorkerInAGitRepository() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let repository = tempDir.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let outside = tempDir.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        var briefs: [String: String] = [:]
        for folder in [repository, outside] {
            let inbox = InboxStore(workspaceRoot: folder.path)
            let worker = try coordinator.newSession(cwd: folder.path, agent: .codex)
            coordinator.store.updateState(id: worker.id, to: .ready)
            try await waitForPasteReady(coordinator, sessionId: worker.id)
            let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Work in \(folder.lastPathComponent)", files: [])

            coordinator.dispatchTasks(workspacePath: folder.path, inboxStore: inbox)

            XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered, folder.lastPathComponent)
            briefs[folder.lastPathComponent] = coordinator.recentlyInjectedTexts(sessionId: worker.id).last
        }

        let inRepository = try XCTUnwrap(briefs["checkout"])
        XCTAssertTrue(inRepository.contains("Work in checkout"))
        XCTAssertTrue(inRepository.contains("linkc exclusive"), inRepository)
        let notInRepository = try XCTUnwrap(briefs["notes"])
        XCTAssertTrue(notInRepository.contains("Work in notes"))
        XCTAssertFalse(notInRepository.contains("linkc exclusive"), notInRepository)
    }

    /// `TerminalSessionManager.sendInput` used to be `session(id:)?.sendInput(text)` — a missing
    /// session (a terminal already torn down, or never created) silently returned `Void` with no
    /// trace anywhere that the text was dropped. It must now report the failure, both to the
    /// caller and in the log, so `dispatchTasks` (and anything else that marks delivery state on
    /// the strength of this call) can tell a lost delivery from a real one.
    @MainActor
    func testSendInputToAMissingSessionReportsFailureRatherThanSilentlyDroppingIt() {
        let manager = TerminalSessionManager()
        XCTAssertFalse(manager.sendInput(sessionId: "no-such-session", text: "hello"),
                       "a missing terminal must be reported, not silently swallowed")
    }

    /// A session that was never started (no live child) must report a failed send, and the
    /// manager must propagate that rather than assume success once a `TerminalSession` object
    /// exists. `dispatchTasks` relies on exactly this signal: it marks a task delivered before
    /// the terminal write (`markTaskDelivered`'s own disk I/O sits in between, a real window a
    /// dying child can land in — the same shape of race `terminate()`'s own doc admits can never
    /// be fully closed), and now fails the task immediately when the send comes back `false`
    /// instead of leaving it silently `.delivered` with nothing ever typed.
    @MainActor
    func testSendInputReportsFailureForASessionThatWasNeverStarted() {
        let ws = tempDir.path
        let manager = TerminalSessionManager()
        let terminal = manager.makeSession(id: "never-started", cwd: ws, title: "t", agentKind: .codex)
        XCTAssertFalse(terminal.sendInput("hello"), "an unstarted session must report the send did not go through")
        XCTAssertFalse(manager.sendInput(sessionId: "never-started", text: "hello"),
                       "the manager must propagate the session's own failure to send")
    }

    /// The settle margin must be provable, not just trivially satisfied by the zero used
    /// everywhere else in this file: with a real 2s threshold and a clock the test controls,
    /// delivery is withheld the instant paste negotiates and only happens once the clock reads
    /// past the threshold — no sleep, and no way for the guard to rot into an always-true check.
    @MainActor
    func testDispatchWithholdsDeliveryUntilTheSettleMarginElapsesThenDelivers() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(deliverySettle: AppCoordinator.defaultDeliverySettle, now: clock.now)
        defer { coordinator.shutdown() }

        let assignee = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: assignee.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: assignee.id)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "settle guard", files: [])

        // The instant negotiation completed, the clock has barely moved: the settle margin has
        // not elapsed, so nothing may be delivered yet.
        clock.set(Date())
        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued, "must not deliver before the settle margin elapses")
        XCTAssertFalse(
            coordinator.terminals.session(id: assignee.id)?.recentOutput(lines: 20).contains("[linkC task \(task.shortId)") ?? false,
            "no frame may reach a session that has not settled"
        )

        // Move the clock well past the threshold — no real sleep required — and the same idle,
        // negotiated session becomes a valid candidate.
        clock.set(Date().addingTimeInterval(AppCoordinator.defaultDeliverySettle + 1))
        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered, "must deliver once the settle margin has elapsed")
        let injected = try await waitUntil {
            coordinator.terminals.session(id: assignee.id)?
                .recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)") ?? false
        }
        XCTAssertTrue(injected, "Expected the framed task once the settle margin elapsed")
    }

    /// `pasteReadySince` used to be set lazily on `dispatchTasks`' own first read of
    /// `acceptsPaste` — the only caller, gated behind a queued task existing. A session that
    /// finished negotiating long before any task ever arrived paid the settle margin all over
    /// again once work finally showed up, because the clock only started at that later read. A
    /// tick with nothing queued at all must still capture readiness.
    @MainActor
    func testPasteReadinessIsCapturedOnAnIdleTickBeforeAnyTaskExists() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(deliverySettle: AppCoordinator.defaultDeliverySettle, now: clock.now)
        defer { coordinator.shutdown() }

        let assignee = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: assignee.id, to: .ready)

        // Wait for the mock agent to really negotiate bracketed paste WITHOUT going through
        // `acceptsPaste` — reading that property is itself what sets `pasteReadySince`, and this
        // test must prove the relay's own tick captures readiness, not the act of checking for it.
        let negotiated = try await waitUntil {
            coordinator.terminals.session(id: assignee.id)?.terminalView.getTerminal().bracketedPasteMode ?? false
        }
        XCTAssertTrue(negotiated, "mock agent never negotiated bracketed paste")

        // A tick runs now, with nothing queued at all — the exact case that used to leave
        // `pasteReadySince` untouched.
        clock.set(Date())
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNotNil(coordinator.terminals.session(id: assignee.id)?.pasteReadySince,
                        "a live tick must capture paste readiness even with nothing queued")

        // Move the clock well past the settle margin, then queue a task on the very next tick —
        // the settle clock already started on the earlier idle tick, so delivery is immediate.
        clock.set(Date().addingTimeInterval(AppCoordinator.defaultDeliverySettle + 1))
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "settle guard", files: [])
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered,
                       "the settle margin already elapsed since the session became ready, before any task existed")
    }

    /// A CLI that never enables bracketed paste (an unsupported agent binary, a broken TERM)
    /// used to spin silently, logging "waiting" every tick, until the generic 60-minute queued
    /// expiry finally caught it with no reason more specific than "undelivered for 60m". It must
    /// instead fail fast, with the real reason, well before that.
    @MainActor
    func testATaskWhoseAssigneeNeverNegotiatesPasteFailsFastWithTheRealReason() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)

        // Unlike the shared mock agent, this one never sends the bracketed-paste enable sequence.
        let script = tempDir.appendingPathComponent("never_pastes.sh")
        try "#!/bin/sh\nstty -echo 2>/dev/null\nexec /bin/cat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now, agentPathResolver: { _ in script.path })
        defer { coordinator.shutdown() }

        let assignee = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: assignee.id, to: .ready)

        // Back-dated well past the 2-minute paste-negotiation budget — no real sleep needed.
        let task = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "will never paste",
                              createdAt: Date().addingTimeInterval(-3 * 60))
        var seeded = try inbox.load()
        seeded.tasks.append(task)
        try inbox.saveRaw(seeded)

        // Only a session idle that long without negotiating is given up on: one that just went idle is waited for.
        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued,
                       "time the task spent queued before its session went idle is not held against the session")

        clock.set(Date().addingTimeInterval(3 * 60))
        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)

        let final = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(final.state, .expired)
        XCTAssertEqual(final.cancelReason, "\(AgentKind.codex.displayName) never accepted pasted input")
        let notice = try XCTUnwrap(inbox.load().messages.first { $0.taskId == task.id && $0.kind == .completion })
        XCTAssertTrue(notice.prompt.contains("never accepted pasted input"), notice.prompt)
    }

    /// Test 2d: Legacy v1 `.task` rows are still dispatched once.
    @MainActor
    func testLegacyV1TaskMessageIsStillDispatched() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var seeded = Inbox(workspacePath: ws)
        seeded.messages = [PendingMessage(id: "legacy-1", fromAgent: .claude, toAgent: .codex, prompt: "Old style brief", status: .queued, kind: .task)]
        try inbox.saveRaw(seeded)

        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        coordinator.processPendingMessages(workspacePath: ws)

        // The first tick only spawns: a booting CLI cannot read its terminal yet.
        XCTAssertEqual(try inbox.load().messages.first?.status, .queued)
        let codex = try XCTUnwrap(coordinator.store.sessions.first { $0.agentKind == .codex })
        coordinator.store.updateState(id: codex.id, to: .ready)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.load().messages.first?.status, .delivered)
        let echoed = try await waitUntil {
            coordinator.terminals.session(id: codex.id)?.recentOutput(lines: 10).contains("Old style brief") ?? false
        }
        XCTAssertTrue(echoed)
    }

    /// Test 2d2: A task's notice goes to the session that delegated it only when that session is in
    /// this workspace. The MCP server trusts the caller's `LINKC_SESSION`, so a `fromSessionId` from
    /// another project must not pull this workspace's notice into that project's terminal.
    @MainActor
    func testANoticeIsNotRoutedToADelegatorInAnotherWorkspace() async throws {
        let ws = tempDir.path
        let otherWs = tempDir.appendingPathComponent("other-project").path
        try FileManager.default.createDirectory(atPath: otherWs, withIntermediateDirectories: true)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let foreign = try coordinator.newSession(cwd: otherWs, agent: .claude)
        let local = try coordinator.newSession(cwd: ws, agent: .claude)
        for id in [foreign.id, local.id] {
            coordinator.store.updateState(id: id, to: .ready)
            try await waitForPasteReady(coordinator, sessionId: id)
        }

        let inbox = InboxStore(workspaceRoot: ws)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: foreign.id, prompt: "Refactor migrations", files: [])
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "Task \(task.shortId) looks stuck")

        coordinator.processPendingMessages(workspacePath: ws)

        let landed = try await waitUntil {
            coordinator.terminals.session(id: local.id)?.recentOutput(lines: 20).contains(task.shortId) ?? false
        }
        XCTAssertTrue(landed, "the in-workspace session must receive it")
        XCTAssertFalse(
            coordinator.terminals.session(id: foreign.id)?.recentOutput(lines: 20).contains(task.shortId) ?? false,
            "a delegating session in another workspace must not"
        )
    }

    /// A Gemini pool limit holds a Gemini-tier task back, but a Claude-model task is still delivered.
    @MainActor
    func testAnAgyGeminiLimitDoesNotHoldAClaudeModelTask() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        try inbox.recordLimit(agent: .agy, reason: "gemini weekly", cooldown: 3600, pool: "gemini")

        let opusSession = try coordinator.newSession(cwd: tempDir.path, agent: .agy, model: "claude-opus-4-6-thinking")
        coordinator.store.updateState(id: opusSession.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: opusSession.id)

        let claudeTask = try inbox.createTask(from: .claude, to: .agy, model: "claude-opus-4-6-thinking",
                                              prompt: "Opus work", files: [])
        let geminiTask = try inbox.createTask(from: .claude, to: .agy, tier: .standard,
                                              prompt: "Flash work", files: [])

        coordinator.dispatchTasks(workspacePath: tempDir.path, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: claudeTask.id)?.state, .delivered)
        XCTAssertEqual(try inbox.task(id: claudeTask.id)?.assigneeSessionId, opusSession.id,
                       "the Claude-model task goes to the session running that model")
        XCTAssertEqual(try inbox.task(id: geminiTask.id)?.state, .queued)
        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .agy }.map(\.id), [opusSession.id],
                       "no worker is started for the held Gemini task")
    }

    /// A model task with no session on that model starts a worker launched with `--model <id>`.
    @MainActor
    func testAModelTaskStartsAWorkerLaunchedWithThatModel() async throws {
        let argvFile = tempDir.appendingPathComponent("argv-record")
        let script = tempDir.appendingPathComponent("argv_agent.sh")
        try """
            #!/bin/sh
            printf '%s\\n' "$@" > "\(argvFile.path)"
            stty -echo 2>/dev/null
            printf '\\033[?2004h'
            exec /bin/cat
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let coordinator = makeCoordinator(agentPathResolver: { _ in script.path })
        defer { coordinator.shutdown() }
        let session = try coordinator.spawnTeammate(
            in: tempDir.path, agent: .agy, model: "claude-opus-4-6-thinking", asWorker: true)
        XCTAssertEqual(session.model, "claude-opus-4-6-thinking")
        XCTAssertNil(session.modelTier)
        // The mock writes argv after start; give the child a moment.
        var argv: [String] = []
        for _ in 0..<50 {
            argv = ((try? String(contentsOf: argvFile, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
            if argv.contains("--model") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(argv.contains("--model"), "argv=\(argv) model=\(session.model ?? "nil")")
        XCTAssertTrue(argv.contains("claude-opus-4-6-thinking"), "argv=\(argv)")

        // Through the relay: a queued model task with no matching session starts another worker.
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        _ = try inbox.createTask(from: .claude, to: .agy, model: "gemini-3.8-flash-medium",
                                 prompt: "Use Flash.", files: [])
        // The existing Opus worker cannot carry a Flash task, so a new worker is claimed.
        coordinator.store.updateState(id: session.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.dispatchTasks(workspacePath: tempDir.path, inboxStore: inbox)
        let flashWorker = try await waitUntil {
            coordinator.store.sessions.contains {
                $0.agentKind == .agy && $0.isWorker && $0.model == "gemini-3.8-flash-medium"
            }
        }
        XCTAssertTrue(flashWorker, "spawn failure: \(coordinator.lastSpawnFailure.map { String(describing: $0) } ?? "none")")
    }

    /// Test 2e2: A legacy `.task` row is the only message kind that still spawns, and a spawn
    /// failure there must be recorded rather than swallowed. This is the path the old
    /// message-dispatch spawn-failure test covered before every other kind stopped spawning.
    @MainActor
    func testALegacyBriefSpawnFailureIsRecorded() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var seeded = Inbox(workspacePath: ws)
        seeded.messages = [PendingMessage(id: "legacy-fail", fromAgent: .claude, toAgent: .codex, prompt: "Old style brief", status: .queued, kind: .task)]
        try inbox.saveRaw(seeded)

        let coordinator = makeCoordinator(agentPathResolver: { _ in nil })
        defer { coordinator.shutdown() }
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.load().messages.first?.status, .queued)
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "the spawn failed, so no session exists")
        XCTAssertEqual(coordinator.lastSpawnFailure?.agent, .codex, "the failure is recorded, not swallowed")
    }

    @MainActor
    func testALegacyOpenCodeBriefDoesNotSpawnWhenItsTierModelIsNotListed() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var seeded = Inbox(workspacePath: ws)
        seeded.messages = [PendingMessage(
            id: "legacy-opencode", fromAgent: .claude, toAgent: .opencode,
            prompt: "Old style brief", status: .queued, kind: .task)]
        try inbox.saveRaw(seeded)
        let coordinator = makeCoordinator(openCodeModels: { _ in ["opencode/big-pickle"] })
        defer { coordinator.shutdown() }

        coordinator.processPendingMessages(workspacePath: ws)
        let checked = try await waitUntil { coordinator.openCodeModelCheckCount > 0 }
        XCTAssertTrue(checked)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        let failure = try XCTUnwrap(coordinator.lastSpawnFailure)
        XCTAssertEqual(failure.agent, .opencode)
        XCTAssertTrue(failure.error.contains("opencode/deepseek-v4.1-flash-free"), failure.error)
        XCTAssertTrue(failure.error.contains("is not among the models OpenCode lists"), failure.error)
    }

    /// Test 3d: A message linkC relays into a terminal is echoed straight back by the CLI. When
    /// that message quotes a limit phrase — a completion line from a peer legitimately can — the
    /// echo must not be read as this agent hitting its limit, which recorded a cooldown and
    /// errored the session for 15 minutes. Goes through the real relay path (an enqueued message,
    /// ticked and delivered) rather than calling `sendInput` directly: recording now happens
    /// inside the coordinator's own dispatch, so a direct `sendInput` would never be recorded.
    @MainActor
    func testAnInjectedBriefQuotingALimitPhraseIsNotALimit() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)

        _ = try inbox.enqueue(
            from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-0000",
            body: "You've reached your usage limit"
        )
        coordinator.processPendingMessages(workspacePath: ws)
        let echoed = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 20).contains("reached your usage limit") ?? false
        }
        XCTAssertTrue(echoed, "the mock agent never echoed the relayed message back")

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: session.id), "linkC's own text is not a limit")
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude), "no cooldown may be recorded")
        XCTAssertNotEqual(coordinator.store.session(id: session.id)?.state, .error, "the session must not be sidelined")
    }

    /// The reviewer's exact scenario that sank the time-bounded version: a `.completion` is only
    /// ever delivered to an IDLE session, and delivering it does not make the agent do anything —
    /// nothing forces new output. `recentOutput` reads the live viewport, so the same echo row sits
    /// there completely unchanged no matter how long linkC waits. A fixed time window turned that
    /// into a near-deterministic false positive: once the window elapsed, the very same unchanged
    /// echo started reading as a fresh banner. Suppression here has no window to outlive — advancing
    /// the clock by a day must change nothing.
    @MainActor
    func testAnInjectedBriefQuotingALimitPhraseIsStillNotALimitAfterManySimulatedMinutes() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)

        _ = try inbox.enqueue(
            from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-0000",
            body: "You've reached your usage limit"
        )
        coordinator.processPendingMessages(workspacePath: ws)
        let echoed = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 20).contains("reached your usage limit") ?? false
        }
        XCTAssertTrue(echoed, "the mock agent never echoed the relayed message back")

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: session.id), "a fresh echo of linkC's own text is not a limit")
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude))

        // No further output arrives — the session stays idle, and the same unchanged echo is all
        // that is on screen. Advance the clock a full simulated day, well past the old 180s window.
        clock.set(clock.now().addingTimeInterval(60 * 60 * 24))
        XCTAssertFalse(
            coordinator.checkLimitsAndReroute(for: session.id),
            "an unchanged echo of linkC's own text must never age into a false-positive limit"
        )
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude), "still no cooldown recorded, however much time passed")
        XCTAssertNotEqual(coordinator.store.session(id: session.id)?.state, .error, "the session must not be sidelined")
    }

    /// Test 3e: The agent's own banner still counts — the guard above must not deafen detection.
    @MainActor
    func testAnAgentsOwnLimitBannerIsStillDetected() async throws {
        let ws = tempDir.path
        let script = tempDir.appendingPathComponent("limited_agent.sh")
        try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nprintf 'Error: Rate limit reached. Please wait before retrying.\\r\\n'\nexec /bin/cat\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let coordinator = makeCoordinator(agentPathResolver: { _ in script.path })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .cursor)
        let term = try XCTUnwrap(coordinator.terminals.session(id: session.id))
        let shown = try await waitUntil { term.recentOutput(lines: 20).contains("Rate limit reached") }
        XCTAssertTrue(shown, "the mock agent never printed its banner")

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id), "the agent's own banner is a limit")
        XCTAssertNotNil(try InboxStore(workspaceRoot: ws).isAgentLimited(agent: .cursor))
    }

    /// Test 2e: A tick for a workspace that no longer exists spawns nothing and does not recreate the directory.
    @MainActor
    func testMissingWorkspaceTickSpawnsNothingAndDoesNotRecreateDirectory() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let ws = tempDir.appendingPathComponent("vanishing").path
        let inbox = InboxStore(workspaceRoot: ws)
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "brief", files: [])
        try FileManager.default.removeItem(atPath: ws)

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertTrue(coordinator.store.sessions.isEmpty, "nothing may be spawned for a missing workspace")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ws), "relay must not recreate a deleted workspace")
    }

    /// The idle-worker phase must not recreate a workspace that was deleted while a worker still
    /// pointed at it — like every other relay phase, it leaves a missing folder alone.
    @MainActor
    func testClosingIdleWorkersNeverRecreatesADeletedWorkspace() throws {
        let coordinator = makeCoordinator()
        let ws = (tempDir.appendingPathComponent("vanishing-\(UUID().uuidString)").path as NSString).standardizingPath
        try FileManager.default.createDirectory(atPath: ws, withIntermediateDirectories: true)
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        defer {
            coordinator.stopSession(worker.id)
            coordinator.shutdown()
        }
        try FileManager.default.removeItem(atPath: ws)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: InboxStore(workspaceRoot: ws))

        XCTAssertFalse(FileManager.default.fileExists(atPath: ws), "the phase must not recreate a deleted workspace")
    }

    /// A spawn that cannot happen must say so. Otherwise the task is retried every second for
    /// four hours and the only symptom is silence.
    @MainActor
    func testASpawnFailureIsLoggedAndLeavesTheTaskQueued() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        // No resolver entry for codex: the executable cannot be found.
        let coordinator = makeCoordinator(agentPathResolver: { _ in nil })
        defer { coordinator.shutdown() }

        let task = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "brief", files: [])
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "nothing was spawned")
        XCTAssertEqual(coordinator.lastSpawnFailure?.agent, .codex, "the failure is recorded, not swallowed")
    }

    /// Spawning stays for task briefs only. A peer note with no live target session must wait for
    /// one to exist rather than spawn one — no spawn is even attempted, so there is nothing to
    /// fail. Spawn-failure recording for task briefs is still covered by
    /// `testASpawnFailureIsLoggedAndLeavesTheTaskQueued` above.
    @MainActor
    func testAMessageForAMissingSessionWaitsInsteadOfSpawningOne() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(agentPathResolver: { _ in nil })
        defer { coordinator.shutdown() }

        let msg = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "should never land")
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.load().messages.first { $0.id == msg.id }?.status, .queued)
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "nothing was spawned")
        XCTAssertNil(coordinator.lastSpawnFailure, "no spawn was even attempted")
    }

    /// A limit on a session with nothing in flight records the limit and stops. It must never
    /// invent work: linkC used to create a "continue from the handoff" task for a peer, and a
    /// false-positive match then spent that peer's quota on work nobody requested — six times in
    /// one sitting, because each invented task failed within seconds and so never counted as the
    /// "recent reroute" that was supposed to suppress the next one.
    @MainActor
    func testALimitWithNothingInFlightNeverInventsATask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .working)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Usage cap hit.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Usage cap hit") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude), "the limit itself is still recorded")
        XCTAssertTrue(try inbox.openTasks().isEmpty, "no task may be invented")

        // A second tick must not invent one either, however the first was suppressed.
        _ = coordinator.checkLimitsAndReroute(for: session.id)
        XCTAssertTrue(try inbox.openTasks().isEmpty, "still no invented task on a later tick")
    }

    /// Test 3: Rate limit on a started task cancels it, writes the handoff with the task's brief, and creates a hop+1 task.
    @MainActor
    func testRateLimitCancelsOriginalTaskWritesHandoffAndCreatesHopOneTask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let sourceSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: sourceSession.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build high-throughput streaming proxy", files: ["Proxy.swift"])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: sourceSession.id)
        try inbox.markTaskStarted(taskId: original.id)

        coordinator.terminals.sendInput(sessionId: sourceSession.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: sourceSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: sourceSession.id))
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))

        let cancelled = try XCTUnwrap(inbox.task(id: original.id))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.cancelReason?.hasPrefix("rerouted to") ?? false)

        let handoff = try String(contentsOf: URL(fileURLWithPath: ws).appendingPathComponent(".linkc/HANDOFF.md"), encoding: .utf8)
        XCTAssertTrue(handoff.contains("Build high-throughput streaming proxy"))
        XCTAssertFalse(handoff.contains("[linkC task"), "handoff goal must be the brief, never a frame")

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.fromAgent, .cursor, "delegator is preserved across hops")
        XCTAssertNotEqual(copy.toAgent, .claude)
        XCTAssertEqual(copy.prompt, original.prompt)
        XCTAssertEqual(copy.files, ["Proxy.swift"])
        XCTAssertNotNil(coordinator.store.sessions.first { $0.agentKind == copy.toAgent })

        let notice = try XCTUnwrap(inbox.load().messages.first { $0.kind == .notice })
        XCTAssertEqual(notice.toAgent, .cursor)
        XCTAssertTrue(notice.prompt.hasPrefix("[linkC notice]"))
        XCTAssertTrue(notice.prompt.contains("reached usage limit"))
    }

    /// A notice is never typed, so an orchestrator that does not poll its inbox never learned its task had
    /// left a limited worker. The delegator is also told in a line linkC types, as it is told of an outcome:
    /// which agent hit its limit, and which task carries the work on.
    @MainActor
    func testARerouteTellsItsDelegatorInALineLinkCTypes() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build the streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)
        try inbox.markTaskStarted(taskId: original.id)
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(shown)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        let line = try XCTUnwrap(inbox.load().messages.first { $0.kind == .completion && $0.taskId == copy.id })
        XCTAssertEqual(line.toAgent, .cursor)
        XCTAssertTrue(line.prompt.hasPrefix("[linkC task \(copy.shortId)] moved:"),
                      "it is filed under the task that carries the work on: \(line.prompt)")
        XCTAssertTrue(line.prompt.contains("usage limit"), line.prompt)
        XCTAssertTrue(line.prompt.contains(original.shortId), "it names the task that left: \(line.prompt)")
        XCTAssertTrue(line.prompt.contains(copy.toAgent.displayName), line.prompt)
        for agent in AgentKind.allCases {
            XCTAssertNil(LimitDetector.detectLimit(inOutput: line.prompt, agent: agent),
                         "repeated by \(agent), the line must not read as that agent's own limit: \(line.prompt)")
        }
    }

    /// A delegator of the same kind as the worker is a different session, and waits on the task all the same.
    @MainActor
    func testADelegatorOfTheSameAgentIsStillToldOfTheMove() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let delegator = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: delegator.id, to: .ready)
        let source = try coordinator.newSession(cwd: ws, agent: .claude, asWorker: true)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .claude, to: .claude, fromSessionId: delegator.id,
                                            prompt: "Build the streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)
        try inbox.markTaskStarted(taskId: original.id)
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await printed("Rate limit reached", by: source.id, in: coordinator)
        XCTAssertTrue(shown)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertTrue(try inbox.load().messages.contains { $0.kind == .completion && $0.taskId == copy.id })
    }

    /// The sending project knows the work only by the copy's id once its pointer has followed it, so the line
    /// about the move has to carry that id to find the session that asked rather than the first of its kind.
    @MainActor
    func testTheMovedLineOfACrossProjectTaskReachesTheSessionThatSentIt() async throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let first = try coordinator.newSession(cwd: home, agent: .codex)
        coordinator.store.updateState(id: first.id, to: .ready)
        let asker = try coordinator.newSession(cwd: home, agent: .codex)
        coordinator.store.updateState(id: asker.id, to: .ready)
        for session in [first, asker] { try await waitForPasteReady(coordinator, sessionId: session.id) }
        let worker = try coordinator.newSession(cwd: away, agent: .claude)
        coordinator.store.updateState(id: worker.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: away, agent: .cursor)
        coordinator.store.updateState(id: peer.id, to: .ready)

        let task = try awayInbox.createTask(
            from: .codex, to: .claude, fromSessionId: asker.id, prompt: "Build the ledger", files: [], fromProject: home
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: asker.id))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.markTaskStarted(taskId: task.id)
        coordinator.terminals.sendInput(sessionId: worker.id, text: "Rate limit reached\n")
        let banner = try await printed("Rate limit reached", by: worker.id, in: coordinator)
        XCTAssertTrue(banner)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))
        let copy = try XCTUnwrap(awayInbox.openTasks().first { $0.hop == 1 })

        coordinator.processPendingMessages(workspacePath: away)
        coordinator.processPendingMessages(workspacePath: home)

        let line = "[linkC task \(copy.shortId)] moved:"
        let atAsker = try await printed(line, by: asker.id, in: coordinator)
        XCTAssertTrue(atAsker, "the session that sent the task is the one told")
        XCTAssertFalse(coordinator.terminals.session(id: first.id)?.recentOutput(lines: 20).contains("usage limit") ?? true,
                       "another session of its kind did not send it")
    }

    /// A cancel queues a stop notice for the worker. When the worker closes first, there is nothing left to
    /// stop and nothing to alert the user about.
    @MainActor
    func testTheStopNoticeOfAWorkerThatHasClosedIsDroppedQuietly() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "stop me", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.cancelTask(taskId: task.id, reason: "no longer needed")
        let notice = try inbox.enqueue(
            from: .claude, to: .codex, kind: .completion, taskId: task.id, toSessionId: worker.id,
            body: "cancelled: no longer needed. Stop work on it.")
        coordinator.stopSession(worker.id)

        coordinator.dispatchMessages(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.load().messages.first { $0.id == notice.id }?.status, .failed)
        XCTAssertFalse(sink.deliveries.contains { $0.title.contains("not delivered") },
                       sink.deliveries.map(\.title).joined(separator: ", "))
    }

    /// The line reaches the delegator's own terminal even though the task it is about is already cancelled.
    @MainActor
    func testTheLineAboutAReroutedTaskIsTypedIntoItsDelegatorsTerminal() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let delegator = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: delegator.id, to: Self.turnOver)
        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .codex, to: .claude, fromSessionId: delegator.id,
                                            prompt: "Build the streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)
        try inbox.markTaskStarted(taskId: original.id)
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(shown)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        coordinator.dispatchMessages(workspacePath: ws, inboxStore: inbox)

        let typed = try await waitUntil {
            coordinator.terminals.session(id: delegator.id)?.recentOutput(lines: 30)
                .contains("moved: \(AgentKind.claude.displayName) reached its usage limit") ?? false
        }
        XCTAssertTrue(typed, coordinator.terminals.session(id: delegator.id)?.recentOutput(lines: 30) ?? "")
    }

    /// A task that finished under the limit is not announced as stopped.
    @MainActor
    func testALimitMatchOnAFinishedTaskSendsNoLineToItsDelegator() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let finished = try inbox.createTask(from: .cursor, to: .claude, prompt: "Already done", files: [])
        try inbox.markTaskDelivered(taskId: finished.id, sessionId: source.id)
        try inbox.markTaskStarted(taskId: finished.id)
        try inbox.cancelTask(taskId: finished.id, reason: "done elsewhere")
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(shown)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        XCTAssertFalse(try inbox.load().messages.contains { $0.kind == .completion && $0.taskId == finished.id })
    }

    /// A manager and its worker whose task has ended, with the manager's follow-up to it delivered or not.
    @MainActor
    private func limitedOnAFollowUp(_ coordinator: AppCoordinator, inbox: InboxStore, followUp: Bool) async throws
        -> (lead: Session, worker: Session, task: TaskRecord) {
        let ws = tempDir.path
        let lead = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: lead.id, to: Self.turnOver)
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        coordinator.store.updateState(id: worker.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: lead.id, prompt: "Draw the herbalist", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.cancelTask(taskId: task.id, reason: "good enough")
        if followUp {
            let note = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: worker.id, body: "Make the hat taller")
            try inbox.markMessageDelivered(id: note.id)
        }
        coordinator.terminals.sendInput(sessionId: worker.id, text: "You've hit your usage limit. Try again later.\n")
        let shown = try await printed("hit your usage limit", by: worker.id, in: coordinator)
        XCTAssertTrue(shown)
        return (lead, worker, task)
    }

    /// A worker is often sent more to do after its task has ended. No task is open then, so nothing else would
    /// say that the limit stopped it, and the manager would wait for an answer that never comes.
    @MainActor
    func testALimitOnAFollowUpIsTypedIntoTheTerminalOfTheSessionThatSentIt() async throws {
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (lead, worker, task) = try await limitedOnAFollowUp(coordinator, inbox: inbox, followUp: true)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        let line = try XCTUnwrap(inbox.load().messages.first { $0.kind == .completion && $0.taskId == task.id && $0.toAgent == .claude })
        XCTAssertTrue(line.prompt.contains("Codex reached its usage limit"), line.prompt)
        for agent in AgentKind.allCases {
            XCTAssertNil(LimitDetector.detectLimit(inOutput: line.prompt, agent: agent), "\(agent) must not read it as its own limit")
        }
        coordinator.dispatchMessages(workspacePath: tempDir.path, inboxStore: inbox)
        let typed = try await printed("Codex reached its usage limit", by: lead.id, in: coordinator)
        XCTAssertTrue(typed)
        XCTAssertTrue(try inbox.openTasks().isEmpty, "no task may be invented")
    }

    /// Opening a stopped session clears its error, and with it the row's words: its header still says that a limit
    /// stopped it, until it works again.
    @MainActor
    func testASessionALimitStoppedIsStillKnownAsSuchOnceOpenedUntilItWorksAgain() async throws {
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (lead, worker, _) = try await limitedOnAFollowUp(coordinator, inbox: inbox, followUp: true)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        coordinator.focusSession(worker.id)
        XCTAssertNotEqual(coordinator.store.session(id: worker.id)?.state, .error)
        coordinator.sampleAgentStates()
        XCTAssertTrue(coordinator.wasStoppedAtLimit(worker.id))
        XCTAssertFalse(coordinator.wasStoppedAtLimit(lead.id))

        coordinator.store.updateState(id: worker.id, to: .working)
        XCTAssertFalse(coordinator.wasStoppedAtLimit(worker.id))
        coordinator.sampleAgentStates()
        coordinator.store.updateState(id: worker.id, to: .finished)
        XCTAssertFalse(coordinator.wasStoppedAtLimit(worker.id), "it has worked since")
    }

    @MainActor
    func testALimitAfterATaskEndedWithNothingSentSinceTellsNobody() async throws {
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (_, worker, _) = try await limitedOnAFollowUp(coordinator, inbox: inbox, followUp: false)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        XCTAssertFalse(try inbox.load().messages.contains { $0.kind == .completion }, "nobody waits on it")
    }

    /// The line about a limited follow-up is the only word of it: one the inbox cannot take goes out on the next tick.
    @MainActor
    func testALimitedFollowUpsLineIsWrittenOnTheNextTickWhenTheInboxCouldNotTakeIt() async throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (_, worker, task) = try await limitedOnAFollowUp(coordinator, inbox: inbox, followUp: true)
        func lines() throws -> Int { try inbox.load().messages.filter { $0.kind == .completion && $0.taskId == task.id }.count }

        let folder = URL(fileURLWithPath: ws).appendingPathComponent(".linkc").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        XCTAssertEqual(try lines(), 0)

        coordinator.sendPendingDelegatorNotices(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try lines(), 1)
        coordinator.sendPendingDelegatorNotices(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try lines(), 1, "once")
    }

    /// A task that stays with a limited worker: its delegator reads which agent stopped, until when, and what to do.
    /// A stall reported earlier does not swallow it.
    @MainActor
    func testTheLineAboutATaskHeldByALimitSaysSoAndUntilWhenEvenAfterAnEarlierStall() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        coordinator.store.updateState(id: worker.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .codex, prompt: "Third try", files: [], hop: 2)
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.setStuckNotified(taskId: task.id, at: Date().addingTimeInterval(-600))
        coordinator.terminals.sendInput(sessionId: worker.id, text: "You've hit your usage limit. Try again later.\n")
        let shown = try await printed("hit your usage limit", by: worker.id, in: coordinator)
        XCTAssertTrue(shown)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        coordinator.watchStuckTasks(workspacePath: ws, inboxStore: inbox)
        coordinator.watchStuckTasks(workspacePath: ws, inboxStore: inbox)

        let lines = try inbox.load().messages.filter { $0.kind == .completion && $0.taskId == task.id }
        XCTAssertEqual(lines.count, 1, "\(lines.map(\.prompt))")
        let line = try XCTUnwrap(lines.first).prompt
        let end = try XCTUnwrap(inbox.isAgentLimited(agent: .codex)).cooldownExpiresAt
        XCTAssertTrue(line.contains("Codex reached its usage limit"), line)
        XCTAssertTrue(line.contains(MCPServer.limitEndText(end)), line)
        XCTAssertTrue(line.contains("linkc_cancel_task(\"\(task.id)\")"), line)
        XCTAssertNil(LimitDetector.detectLimit(inOutput: line, agent: .cursor))
    }

    /// The session that gave a worker its task hears that it is done. The user does not, and one key typed into the
    /// worker, which makes it theirs to close, changes nothing; a manager and a session of their own still tell them.
    @MainActor
    func testAWorkersFinishedTurnsDoNotNotifyTheUserEvenAfterTheyTypedIntoIt() throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }
        func finished(_ role: SessionRole?) throws -> Session {
            let origin = role.map { SessionOrigin(role: $0, taskId: "T", parentSessionId: "lead", homeProject: nil) }
            var session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, asWorker: role != nil, origin: origin)
            session.state = .finished
            return session
        }
        func told(_ session: Session) -> Int { sink.deliveries.filter { $0.id == session.id }.count }

        var worker = try finished(.worker)
        coordinator.notifyUnlessWatched(worker)
        worker.isWorker = false   // what typing into it does
        coordinator.notifyUnlessWatched(worker)
        XCTAssertEqual(told(worker), 0)
        worker.state = .waitingPermission
        coordinator.notifyUnlessWatched(worker)
        XCTAssertEqual(told(worker), 1, "only the user can answer it")

        for role in [nil, SessionRole.manager] {
            let session = try finished(role)
            coordinator.notifyUnlessWatched(session)
            XCTAssertEqual(told(session), 1)
        }
    }

    /// The worker a limit stopped has nothing left to do once its task has moved to another agent, and it
    /// would otherwise sit at its banner, open, until the limit ends. It goes after the completion grace.
    @MainActor
    func testAWorkerWhoseTaskMovedOffAUsageLimitIsClosedAfterTheGrace() async throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }

        let source = try coordinator.newSession(cwd: ws, agent: .claude, asWorker: true)
        // The session on screen is never closed, so the user is looking at a shell, not at the worker.
        _ = try coordinator.newSession(cwd: ws, agent: .shell)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build the streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)
        try inbox.markTaskStarted(taskId: original.id)
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(shown)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))
        XCTAssertEqual(coordinator.store.session(id: source.id)?.state, .error)

        clock.set(Date().addingTimeInterval(30))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: source.id), "inside the completion grace")

        clock.set(Date().addingTimeInterval(90))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: source.id), "its task moved on, so nothing keeps it open")
    }

    /// A session the user opened is never closed for hitting a limit.
    @MainActor
    func testASessionTheUserOwnsIsNotClosedForHittingAUsageLimit() async throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }

        let mine = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: mine.id, to: Self.turnOver)
        coordinator.terminals.sendInput(sessionId: mine.id, text: "Rate limit reached. Please try again later.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: mine.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(shown)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: mine.id))

        clock.set(Date().addingTimeInterval(3600))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
    }

    /// The memo a reroute writes holds what the sender gave the task, beside the goal, so the next agent reads
    /// the context and output format whichever way it learns of the work.
    @MainActor
    func testRateLimitHandoffMemoCarriesTheTasksContextAndOutputFormat() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let sourceSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: sourceSession.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build the streaming proxy", files: ["Proxy.swift"],
                                            context: "The proxy lives in Proxy.swift.", outputFormat: "A numbered list.")
        try inbox.markTaskDelivered(taskId: original.id, sessionId: sourceSession.id)
        try inbox.markTaskStarted(taskId: original.id)

        coordinator.terminals.sendInput(sessionId: sourceSession.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: sourceSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: sourceSession.id))

        let handoff = try String(contentsOf: URL(fileURLWithPath: ws).appendingPathComponent(".linkc/HANDOFF.md"), encoding: .utf8)
        XCTAssertTrue(handoff.contains("## Goal\nBuild the streaming proxy\n\n## Context\nThe proxy lives in Proxy.swift.\n\n## Output format\nA numbered list.\n\n## Git Status Summary"), handoff)
    }

    /// Test 4: Circuit breaker stops re-route after 2 hops and posts an alert notification.
    @MainActor
    func testCircuitBreakerStopsRerouteAfterTwoHops() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let hop2 = try inbox.createTask(from: .codex, to: .claude, prompt: "Complex distributed algorithm", files: [], hop: 2)
        try inbox.markTaskDelivered(taskId: hop2.id, sessionId: session.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "You've reached your usage limit\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("reached your usage limit") ?? false
        }
        XCTAssertTrue(outputReady)

        _ = coordinator.checkLimitsAndReroute(for: session.id)

        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))
        XCTAssertFalse(try inbox.load().tasks.contains { $0.hop > 2 })
        XCTAssertEqual(try inbox.task(id: hop2.id)?.state, .delivered, "breaker leaves the task for the delegator")
        XCTAssertTrue(try inbox.load().messages.contains { $0.kind == .notice && $0.toAgent == .codex })
        XCTAssertTrue(sink.deliveries.contains { $0.title == "linkC: Swarm Rate Limited" && $0.body.contains("Pausing auto-delegation") })
        XCTAssertEqual(coordinator.store.sessions.count, 1)
    }

    /// Test 5: Stop hook and session start hook trigger pending message processing.
    @MainActor
    func testHookStopTriggersPendingMessageProcessing() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        try coordinator.start()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude)

        // Delegate a task to claude
        let task = try inbox.createTask(from: .codex, to: .claude, prompt: "Review PR #42", files: [])

        // Session starts in .working
        coordinator.store.updateState(id: session.id, to: .working)

        // Simulate stop hook event
        coordinator.handle(HookEvent(kind: .stop, linkcSessionId: session.id, claudeSessionId: "c1", cwd: ws))

        // State is now finished, and processPendingMessages should have been triggered by .stop hook
        let delivered = try await waitUntil {
            (try? inbox.task(id: task.id))?.state == .delivered
        }
        XCTAssertTrue(delivered, "Stop hook should have triggered pending message delivery")
    }

    /// Test 6: sampleAgentStates preserves .error state when rate limit is detected on a non-Claude session.
    @MainActor
    func testSampleAgentStatesPreservesErrorStateOnRateLimit() async throws {
        let ws = tempDir.path
        let script = tempDir.appendingPathComponent("limited_codex_agent.sh")
        try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nprintf '429 Too Many Requests\\r\\n'\nexec /bin/cat\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let coordinator = makeCoordinator(agentPathResolver: { _ in script.path })
        defer { coordinator.shutdown() }

        // Create a non-Claude session in .working state, whose own mock agent prints the banner.
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: session.id, to: .working)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("429 Too Many Requests") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")

        // Run sampleAgentStates (which runs rate limit check then activity check in same tick)
        coordinator.sampleAgentStates()

        // Verify the store state remains .error and was not overwritten back to .finished
        let updatedSession = coordinator.store.session(id: session.id)
        XCTAssertEqual(updatedSession?.state, .error, "Session state must remain .error and not be overwritten to .finished")
    }

    /// Test 7: Old cancelled/rerouted history does not block rerouting the current task.
    @MainActor
    func testRerouteIsScopedToCurrentTaskNotHistory() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let old = try inbox.createTask(from: .claude, to: .cursor, prompt: "Old task from yesterday", files: [], hop: 1)
        try inbox.cancelTask(taskId: old.id, reason: "rerouted to Codex after limit")

        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: Self.turnOver)
        let fresh = try inbox.createTask(from: .codex, to: .claude, prompt: "New fresh task to run", files: ["Fresh.swift"])
        try inbox.markTaskDelivered(taskId: fresh.id, sessionId: claudeSession.id)

        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached. Try later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: claudeSession.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.prompt == "New fresh task to run" })
        XCTAssertEqual(copy.hop, 1)
        XCTAssertEqual(try inbox.task(id: fresh.id)?.state, .cancelled)
    }

    /// Test 8: Uninstalled candidates are skipped.
    @MainActor
    func testCheckLimitsAndRerouteSkipsUninstalledCandidateAgents() async throws {
        let ws = tempDir.path
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            try? "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n".write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = (try? FileManager.default.attributesOfItem(atPath: scriptURL.path)) ?? [:]
            attrs[.posixPermissions] = 0o755
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }
        let settingsDir = tempDir.appendingPathComponent("settings_uninstalled_test")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: RecordingSink(), now: { Date() }),
            claudePath: scriptURL.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest_uninstalled_test"),
            agentPathResolver: { kind in kind == .codex ? nil : scriptURL.path },
            modelLists: TestModelLists.none,
            isWatching: { _ in false }
        )
        defer { coordinator.shutdown() }

        let inbox = InboxStore(workspaceRoot: ws)
        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, prompt: "Deploy service mesh", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: claudeSession.id)

        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: claudeSession.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .agy, "Uninstalled .codex must be skipped; .agy must be selected")
    }

    /// A capped agent's task can move to Grok when Grok is the one installed peer left.
    @MainActor
    func testACappedTaskCanRerouteToGrok() async throws {
        let ws = tempDir.path
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            try? "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n".write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = (try? FileManager.default.attributesOfItem(atPath: scriptURL.path)) ?? [:]
            attrs[.posixPermissions] = 0o755
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }
        let settingsDir = tempDir.appendingPathComponent("settings_grok_reroute_test")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: RecordingSink(), now: { Date() }),
            claudePath: scriptURL.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest_grok_reroute_test"),
            agentPathResolver: { kind in kind == .grok ? scriptURL.path : nil },
            userHome: tempDir.appendingPathComponent("home"),
            modelSettings: { .seeded },
            modelLists: TestModelLists.none,
            openCodeModels: { _ in ["opencode/big-pickle"] },
            isWatching: { _ in false }
        )
        defer { coordinator.shutdown() }

        let inbox = InboxStore(workspaceRoot: ws)
        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, prompt: "Deploy service mesh", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: claudeSession.id)

        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: claudeSession.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .grok)
    }

    /// A capped agent's task can move to OpenCode when OpenCode is the one installed peer left.
    @MainActor
    func testACappedTaskCanRerouteToOpenCode() async throws {
        let ws = tempDir.path
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n".write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = try FileManager.default.attributesOfItem(atPath: scriptURL.path)
            attrs[.posixPermissions] = 0o755
            try FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }
        let settingsDir = tempDir.appendingPathComponent("settings_opencode_reroute_test")
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: RecordingSink(), now: { Date() }),
            claudePath: scriptURL.path,
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest_opencode_reroute_test"),
            agentPathResolver: { kind in kind == .opencode ? scriptURL.path : nil },
            userHome: tempDir.appendingPathComponent("home"),
            modelSettings: { .seeded },
            modelLists: TestModelLists.none,
            openCodeModels: { _ in ["opencode/deepseek-v4.1-flash-free"] },
            isWatching: { _ in false }
        )
        defer { coordinator.shutdown() }

        let inbox = InboxStore(workspaceRoot: ws)
        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, prompt: "Deploy service mesh", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: claudeSession.id)

        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)
        let limitScreen = try XCTUnwrap(coordinator.terminals.session(id: claudeSession.id)?.screenSnapshot())

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: claudeSession.id, screen: limitScreen), "the listing starts off the main actor")
        let checked = try await waitUntil { coordinator.openCodeModelCheckCount > 0 }
        XCTAssertTrue(checked)
        XCTAssertEqual(coordinator.openCodeModelAvailability(in: ws, tier: .light), .available)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: claudeSession.id, screen: limitScreen))
        let copy = try XCTUnwrap(inbox.load().tasks.first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .opencode)
    }

    @MainActor
    func testACappedTaskDoesNotRerouteToOpenCodeWhenItsTierModelIsNotListed() async throws {
        let ws = tempDir.path
        let sink = RecordingSink()
        let coordinator = makeCoordinator(
            sink: sink,
            models: .seeded,
            agentPathResolver: { kind in kind == .opencode ? "/usr/bin/true" : nil },
            openCodeModels: { _ in ["opencode/deepseek-v4.1-flash-free"] })
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: ws)
        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let task = try inbox.createTask(
            from: .cursor, to: .claude, tier: .standard, prompt: "Deploy service mesh", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: source.id)
        coordinator.terminals.sendInput(sessionId: source.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)
        let limitScreen = try XCTUnwrap(coordinator.terminals.session(id: source.id)?.screenSnapshot())

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: source.id, screen: limitScreen), "the main actor waits without blocking")
        let checked = try await waitUntil { coordinator.openCodeModelCheckCount > 0 }
        XCTAssertTrue(checked)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id, screen: limitScreen))

        XCTAssertNil(try inbox.load().tasks.first { $0.hop == 1 })
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered, "the original remains with its assignee")
        let reason = "opencode/big-pickle (opencode tier standard) is not among the models OpenCode lists"
        XCTAssertTrue(try inbox.load().messages.contains { $0.kind == .notice && $0.prompt.contains(reason) })
        XCTAssertTrue(sink.deliveries.contains { $0.body.contains(reason) })
    }

    /// Test 9: checkLimitsAndReroute ignores ended sessions.
    @MainActor
    func testCheckLimitsAndRerouteIgnoredWhenSessionIsEnded() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        // Transition session to .ended
        coordinator.store.updateState(id: claudeSession.id, to: .ended)

        // Inject rate limit pattern
        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached. Try later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        // Calling checkLimitsAndReroute on .ended session must return false and not record a limit
        let rerouted = coordinator.checkLimitsAndReroute(for: claudeSession.id)
        XCTAssertFalse(rerouted, "checkLimitsAndReroute must ignore ended sessions")

        let limitStatus = try inbox.isAgentLimited(agent: .claude)
        XCTAssertNil(limitStatus, "No limit should be recorded for an ended session")
    }

    /// Test 10: Candidates with an active session in the workspace are preferred.
    @MainActor
    func testCheckLimitsAndReroutePrioritizesAgentWithActiveSessionInWorkspace() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: Self.turnOver)
        let cursorSession = try coordinator.newSession(cwd: ws, agent: .cursor)
        coordinator.store.updateState(id: cursorSession.id, to: .ready)

        let task = try inbox.createTask(from: .shell, to: .claude, prompt: "Refactor router", files: ["Router.swift"])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: claudeSession.id)

        coordinator.terminals.sendInput(sessionId: claudeSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: claudeSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: claudeSession.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .cursor, "Active .cursor session in workspace must be prioritized over .codex")
    }

    /// Test 11: The limit alert to the delegator is a notice (never injected) and a desktop notification.
    @MainActor
    func testLimitDetectionSendsNoticeToDelegatingAgent() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        let codexSession = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: codexSession.id, to: .finished)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Optimize database indices", files: ["schema.sql"])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: codexSession.id)

        coordinator.terminals.sendInput(sessionId: codexSession.id, text: "429 Too Many Requests\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: codexSession.id)?.recentOutput(lines: 10).contains("429 Too Many Requests") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: codexSession.id))
        let notice = try XCTUnwrap(inbox.load().messages.first { $0.kind == .notice && $0.fromAgent == .codex && $0.toAgent == .claude })
        XCTAssertTrue(notice.prompt.contains("Codex reached usage limit: '429 Too Many Requests'"))
        XCTAssertTrue(notice.prompt.contains("Free fallback model"))
        XCTAssertEqual(notice.taskId, task.id)
        XCTAssertTrue(sink.deliveries.contains { $0.title == "linkC: Codex Rate Limited" && $0.body.contains("429 Too Many Requests") })
    }

    @MainActor
    func testFreebuffLimitDuringAWorkingTaskIsReportedImmediatelyAndNeverAsDone() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .freebuff)
        coordinator.store.updateState(id: worker.id, to: .working)
        let task = try inbox.createTask(from: .claude, to: .freebuff, prompt: "Deep research", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)

        let rows = try CodexScreenFixture.rows("freebuff-source-session-limit")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id, screen: ScreenSnapshot(rows: rows)))
        XCTAssertNotEqual(try inbox.task(id: task.id)?.state, .done)
        let notice = try XCTUnwrap(inbox.load().messages.first { $0.kind == .notice && $0.taskId == task.id })
        XCTAssertTrue(notice.prompt.contains("Freebuff reached usage limit"), notice.prompt)
        XCTAssertFalse(notice.prompt.contains("Free fallback model"), notice.prompt)
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .freebuff))
    }

    @MainActor
    func testCursorLimitNoticeDoesNotClaimItHasAFallbackTier() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .cursor)
        coordinator.store.updateState(id: worker.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .claude, to: .cursor, prompt: "Investigate", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(
            for: worker.id,
            screen: ScreenSnapshot(rows: ["Rate limit reached. Try again later."])
        ))
        let notice = try XCTUnwrap(inbox.load().messages.first { $0.kind == .notice && $0.taskId == task.id })
        XCTAssertFalse(notice.prompt.contains("Free fallback model"), notice.prompt)
    }

    /// The reroute notice must name the fallback from the live, user-editable model settings —
    /// not `AgentModelCatalog`'s hardcoded list, which is stale seed data (it still names models
    /// no provider serves any more).
    @MainActor
    func testRerouteNoticeNamesTheLiveFallbackModelNotTheStaleCatalog() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("codex-custom-light", for: .codex, tier: .light)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let codexSession = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: codexSession.id, to: .finished)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Optimize database indices", files: ["schema.sql"])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: codexSession.id)

        coordinator.terminals.sendInput(sessionId: codexSession.id, text: "429 Too Many Requests\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: codexSession.id)?.recentOutput(lines: 10).contains("429 Too Many Requests") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: codexSession.id))
        let notice = try XCTUnwrap(inbox.load().messages.first { $0.kind == .notice && $0.fromAgent == .codex && $0.toAgent == .claude })
        XCTAssertTrue(notice.prompt.contains("codex-custom-light"), notice.prompt)
        XCTAssertFalse(notice.prompt.contains("GPT-4o"), "must not fall back to the stale hardcoded catalog")
    }

    /// Test 11b: A rerouted session is never re-processed on the next tick — the limit text is
    /// still in its buffer, but the source is `.error`, so no second hop+1 task and no second notice.
    @MainActor
    func testRerouteIsIdempotentAcrossTicks() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let sourceSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: sourceSession.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build high-throughput streaming proxy", files: ["Proxy.swift"])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: sourceSession.id)
        try inbox.markTaskStarted(taskId: original.id)

        coordinator.terminals.sendInput(sessionId: sourceSession.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: sourceSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: sourceSession.id))
        let firstCopy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        let stateAfterFirst = try XCTUnwrap(coordinator.store.session(id: sourceSession.id)).state
        XCTAssertEqual(stateAfterFirst, .error)

        // Next tick: same session, same buffer.
        coordinator.sampleAgentStates()
        _ = coordinator.checkLimitsAndReroute(for: sourceSession.id)

        let hopOne = try inbox.openTasks().filter { $0.hop == 1 }
        XCTAssertEqual(hopOne.count, 1, "second tick must not synthesize another hop-1 task")
        XCTAssertEqual(hopOne.first?.id, firstCopy.id)
        XCTAssertEqual(hopOne.first?.toAgent, firstCopy.toAgent)
        XCTAssertFalse(try inbox.load().tasks.contains { $0.prompt.hasPrefix("Task rerouted from") }, "no synthesized reroute task")

        let notices = try inbox.load().messages.filter { $0.kind == .notice && $0.toAgent == .cursor }
        XCTAssertEqual(notices.count, 1, "delegator is told exactly once")
        XCTAssertEqual(coordinator.store.session(id: sourceSession.id)?.state, stateAfterFirst, "second call leaves the source state alone")
    }

    /// Test 11c: If the assignee finished between the open-tasks read and the cancel, no hop+1 copy
    /// may be created — finished work must never be re-dispatched.
    @MainActor
    func testRerouteSkipsCopyWhenOriginalAlreadyDone() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(banner: "Rate limit reached. Please try again later.")
        defer { coordinator.shutdown() }

        let sourceSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: sourceSession.id, to: Self.turnOver)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Build high-throughput streaming proxy", files: ["Proxy.swift"])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: sourceSession.id)
        try inbox.markTaskStarted(taskId: original.id)

        // Authoritative record reaches .done; a stale open snapshot with the same id is kept so
        // openTasks() still reports it as the current task while cancelTask hits the .done row.
        let staleOpenRecord = try XCTUnwrap(inbox.task(id: original.id))
        try inbox.reportTask(taskId: original.id, report: TaskReport(status: "done", summary: "shipped before the limit hit"))
        try inbox.acceptUnverified(taskId: original.id)
        var seeded = try inbox.load()
        seeded.tasks.append(staleOpenRecord)
        try inbox.saveRaw(seeded)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: sourceSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: sourceSession.id))

        XCTAssertEqual(try inbox.task(id: original.id)?.state, .done)
        XCTAssertFalse(try inbox.load().tasks.contains { $0.hop == 1 }, "finished work must not be re-dispatched")
        XCTAssertFalse(
            try inbox.load().messages.contains { $0.kind == .notice && $0.taskId == original.id },
            "no 'paused' notice for a task that was already done"
        )
    }

    /// A Codex worker holding a started task, its screen showing a limit banner. The worker is a
    /// session of the mock agent, which echoes the banner onto its screen.
    @MainActor
    private func makeWorkerShowingABanner(
        _ coordinator: AppCoordinator, inbox: InboxStore, state: SessionState
    ) async throws -> (session: Session, task: TaskRecord) {
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex)
        coordinator.store.updateState(id: session.id, to: state)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Review the terminal work", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.terminals.sendInput(sessionId: session.id, text: "429 Too Many Requests\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("429 Too Many Requests") ?? false
        }
        XCTAssertTrue(shown, "the mock agent never printed the banner")
        return (session, task)
    }

    /// Task 97273A41 was cancelled and sent to another agent while its Codex worker was still busy
    /// in the same checkout. While the worker's session is working its task is not moved: nothing
    /// is cancelled or copied for another agent, and the delegator is told once, after the hold has
    /// outlasted two quiet periods.
    @MainActor
    func testALimitMatchOnAWorkingAssigneeLeavesItsTaskInPlaceAndTellsTheDelegator() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id), "a working session is not rerouted")
        XCTAssertTrue(
            try inbox.load().messages.filter { $0.kind == .notice }.isEmpty,
            "no 'left with it' notice yet: a worker that stops within a quiet period or two is moved instead"
        )
        currentTime = currentTime.addingTimeInterval(11)
        _ = coordinator.checkLimitsAndReroute(for: worker.id)
        currentTime = currentTime.addingTimeInterval(1)
        _ = coordinator.checkLimitsAndReroute(for: worker.id)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started)
        XCTAssertFalse(try inbox.load().tasks.contains { $0.hop == 1 }, "no copy for another agent")
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.state, .working, "the session is left as it was")
        let notices = try inbox.load().messages.filter { $0.kind == .notice && $0.taskId == task.id }
        XCTAssertEqual(notices.count, 1, "the delegator is told once, not on every tick")
        let notice = try XCTUnwrap(notices.first)
        XCTAssertEqual(notice.toAgent, .claude)
        XCTAssertTrue(notice.prompt.contains("still working"), notice.prompt)
        XCTAssertTrue(notice.prompt.contains(task.shortId), notice.prompt)
        XCTAssertTrue(notice.prompt.contains("linkc_cancel_task(\"\(task.id)\")"), notice.prompt)
    }

    /// The agent is out of quota whether or not its worker is done yet: the cooldown is recorded
    /// when the limit is matched, so a delegation made while the reroute is held goes elsewhere.
    @MainActor
    func testALimitMatchOnAWorkingAssigneeRecordsTheAgentsCooldownAtOnce() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))

        XCTAssertNotNil(try inbox.isAgentLimited(agent: .codex), "the limit is recorded while the reroute is held")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started, "only the reroute waits")
    }

    /// A worker that stays busy (its state never leaves working, or its screen keeps changing)
    /// cannot hold its task for ever: after `limitHoldCap` the task moves anyway.
    @MainActor
    func testARerouteHeldBackForABusyAssigneeGoesAheadOnceTheCapHasPassed() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)

        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))
        currentTime = currentTime.addingTimeInterval(AppCoordinator.limitHoldCap - 1)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id), "still inside the cap")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started)

        currentTime = currentTime.addingTimeInterval(2)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id), "the cap has passed")

        let moved = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(moved.state, .cancelled)
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 && $0.prompt == task.prompt })
        XCTAssertTrue(try XCTUnwrap(moved.cancelReason).contains("held"), moved.cancelReason ?? "nil")
    }

    /// The same banner on a worker whose turn is over (its screen has gone quiet, and its state
    /// says so) is a real limit: the task moves, as before.
    @MainActor
    func testALimitMatchOnAnIdleAssigneeReroutesItsTask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .finished)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        let cancelled = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 && $0.prompt == task.prompt })
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .codex))
    }

    /// A reroute is held while the worker's session is working and goes ahead once its state says
    /// the turn is over, with nothing new on the screen to trigger it.
    @MainActor
    func testARerouteHeldBackForAWorkingAssigneeGoesAheadOnceItsTurnEnds() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))

        coordinator.store.updateState(id: worker.id, to: .finished)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id), "the screen did not change; the worker did")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled)
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 })
    }

    /// A screen still changing counts as activity even when the session's state has not caught up
    /// (a turn end misread, a hook not yet in). The banner just drew, so the screen changed a
    /// moment ago; once it has stayed the same for the quiet period the reroute goes ahead, with
    /// nothing new on the screen to trigger it.
    @MainActor
    func testARerouteHeldBackForAScreenStillChangingGoesAheadOnceItHasBeenQuiet() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (_, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .finished)

        coordinator.sampleAgentStates()
        currentTime = currentTime.addingTimeInterval(3)
        coordinator.sampleAgentStates()
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started, "the screen changed 3s ago")
        XCTAssertFalse(try inbox.load().tasks.contains { $0.hop == 1 })

        currentTime = currentTime.addingTimeInterval(3)
        coordinator.sampleAgentStates()

        let cancelled = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(cancelled.state, .cancelled, "6s of the same screen is quiet")
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 })
    }

    /// A Codex worker holding a started task whose turn ended on its limit: the status row is gone
    /// and a banner is up, but its session says working until the turn-end debounce fires.
    @MainActor
    private func makeWorkerWhoseTurnEndedOnItsLimit(
        _ coordinator: AppCoordinator, inbox: InboxStore
    ) throws -> (session: Session, task: TaskRecord) {
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Review the terminal work", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: session.id, to: .working)
        try showCodexScreen(
            "codex-0.159-turn-finished", on: session.id, of: coordinator,
            replacing: "• done", with: "• 429 Too Many Requests"
        )
        return (session, task)
    }

    /// The reroute a real limit waits for the turn-end debounce; the delegator must not be told the
    /// turn ended without a report about a task that is then moved.
    @MainActor
    func testARerouteHeldBackUntilTheTurnEndIsReadSendsNoTurnEndLine() throws {
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (_, task) = try makeWorkerWhoseTurnEndedOnItsLimit(coordinator, inbox: inbox)

        for _ in 0..<12 {
            coordinator.sampleAgentStates()
            currentTime = currentTime.addingTimeInterval(1)
        }

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled)
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 && $0.prompt == task.prompt })
        XCTAssertFalse(
            try inbox.load().messages.contains { $0.prompt.contains("turn ended without a report") },
            "the task moved, so there is no turn to report on"
        )
    }

    /// The same flow: the hold lasts about one quiet period, so a notice that the task was left
    /// with the worker would be contradicted by the reroute a second later.
    @MainActor
    func testARerouteHeldBackForOneQuietPeriodSendsNoHeldNotice() throws {
        let inbox = InboxStore(workspaceRoot: tempDir.path)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (_, task) = try makeWorkerWhoseTurnEndedOnItsLimit(coordinator, inbox: inbox)

        for _ in 0..<12 {
            coordinator.sampleAgentStates()
            currentTime = currentTime.addingTimeInterval(1)
        }

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled)
        XCTAssertFalse(
            try inbox.load().messages.contains { $0.kind == .notice && $0.prompt.contains("left with it for now") },
            "no 'left with the worker' notice for a task that moved"
        )
    }

    /// A turn that ended while its reroute was held, whose banner then went from the screen, still
    /// owes the worker the nudge the hold kept back.
    @MainActor
    func testATurnEndKeptBackByAHeldRerouteIsNudgedOnceTheBannerIsGone() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 0, "held: the task is about to move")

        coordinator.store.updateState(id: worker.id, to: .finished)
        try showCodexScreen("codex-0.159-turn-finished", on: worker.id, of: coordinator)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started, "no banner, no reroute")
        XCTAssertNotNil(try inbox.task(id: task.id)?.unreportedTurnEndNudgedAt,
                        "the turn ended while the task was held; the worker is nudged once the hold ends")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: worker.id).last, UnreportedTurnEnd.nudge(for: task))
    }

    /// The same when the user opens the worker's tab during the hold: that moves a finished screen-read
    /// session to ready, but its turn is still over and still unreported.
    @MainActor
    func testATurnEndKeptBackByAHeldRerouteIsNudgedEvenIfTheWorkerWasOpenedMeanwhile() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 0, "held: the task is about to move")

        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.store.updateState(id: worker.id, to: .ready)
        try showCodexScreen("codex-0.159-turn-finished", on: worker.id, of: coordinator)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id))

        XCTAssertNotNil(try inbox.task(id: task.id)?.unreportedTurnEndNudgedAt,
                        "the turn is over whether or not the user opened the tab")
    }

    /// In the 97273A41 incident Codex's turn ended on its limit while a `swift test` it had started
    /// went on in the checkout, its footer saying "1 background terminal running". The worker is
    /// quiet and its state says finished, but it is not done: the reroute waits for the terminal,
    /// up to the cap.
    @MainActor
    func testARerouteWaitsForAWorkersBackgroundTerminalUpToTheCap() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Run the whole suite", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: session.id, to: .finished)
        try showCodexScreen(
            "codex-0.159-turn-finished-background-terminal", on: session.id, of: coordinator,
            replacing: "• started", with: "• 429 Too Many Requests"
        )

        coordinator.sampleAgentStates()
        currentTime = currentTime.addingTimeInterval(8)
        coordinator.sampleAgentStates()
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started, "quiet for 8s, but its terminal is still running")
        XCTAssertFalse(try inbox.load().tasks.contains { $0.hop == 1 })

        currentTime = currentTime.addingTimeInterval(AppCoordinator.limitHoldCap)
        coordinator.sampleAgentStates()
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled, "the cap has passed")
        XCTAssertNotNil(try inbox.load().tasks.first { $0.hop == 1 && $0.prompt == task.prompt })
    }

    /// The task keeps why it moved, so the next reroute can be explained from the inbox alone.
    @MainActor
    func testARerouteRecordsWhatTheWorkerWasDoingWhenItMoved() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let (_, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .finished)
        coordinator.sampleAgentStates()
        currentTime = currentTime.addingTimeInterval(8)

        coordinator.sampleAgentStates()

        let reason = try XCTUnwrap(inbox.task(id: task.id)?.cancelReason)
        XCTAssertTrue(reason.hasPrefix("rerouted to"), reason)
        XCTAssertTrue(reason.contains("after limit"), reason)
        XCTAssertTrue(reason.contains("Codex session was finished"), reason)
        XCTAssertTrue(reason.contains("screen unchanged for 8s"), reason)
    }

    /// Test 12: Turn end without a report nudges the worker, then sends exactly one short line, never scrollback,
    /// and never loops.
    @MainActor
    func testTurnEndWithoutReportSendsOneLineOncePerTaskAndNeverScrapes() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        let cursorSession = try coordinator.newSession(cwd: ws, agent: .cursor)
        let task = try inbox.createTask(from: .claude, to: .cursor, prompt: "Build user authentication module", files: ["Auth.swift"])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: cursorSession.id)
        coordinator.store.updateState(id: cursorSession.id, to: .working)

        coordinator.terminals.sendInput(sessionId: cursorSession.id, text: "Generated Auth.swift with 5 tests passing.\n")
        _ = try await waitUntil {
            coordinator.terminals.session(id: cursorSession.id)?.recentOutput(lines: 10).contains("Generated Auth.swift") ?? false
        }

        coordinator.store.updateState(id: cursorSession.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: cursorSession.id, workspacePath: ws), 1, "the nudge")
        coordinator.store.updateState(id: cursorSession.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: cursorSession.id, workspacePath: ws), 1, "the delegator is told")
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: cursorSession.id, workspacePath: ws), 0, "third turn end must not notify again")

        let msgs = try inbox.load().messages
        XCTAssertEqual(msgs.count, 1)
        let line = try XCTUnwrap(msgs.first)
        XCTAssertEqual(line.kind, .completion)
        XCTAssertEqual(line.fromAgent, .cursor)
        XCTAssertEqual(line.toAgent, .claude)
        XCTAssertEqual(line.taskId, task.id)
        XCTAssertTrue(line.prompt.hasPrefix("[linkC task \(task.shortId)] Cursor Agent turn ended without a report again"))
        XCTAssertFalse(line.prompt.contains("Generated Auth.swift"), "terminal output must never be relayed")
        XCTAssertFalse(line.prompt.contains("Build user authentication module"), "brief must not be echoed")

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .delivered, "task stays open for the delegator to decide")
        XCTAssertTrue(sink.deliveries.contains { $0.title == "linkC: Cursor Agent turn ended" })
    }

    /// Spec 2026-12-15 §1: the first silent turn types one line into the worker, the way a task is delivered,
    /// and the delegator hears nothing of it.
    @MainActor
    func testTheFirstSilentTurnNudgesTheWorkerAndTellsTheDelegatorNothing() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let git = ScriptedGit(heads: ["unused"])
        let coordinator = makeCoordinator(sink: sink, git: git)
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: worker.id, to: .finished)

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 1)

        let nudge = "[linkC task \(task.shortId)] Your turn ended with this task still open. "
            + "If it is done, report with linkc_complete_task. If not, keep going."
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: worker.id).last, nudge)
        let shown = try await waitUntil {
            coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 10)
                .contains("[linkC task \(task.shortId)] Your turn ended with this task") ?? false
        }
        XCTAssertTrue(shown, "the nudge never reached the worker's terminal")
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.state, .working, "the worker was set going again")
        XCTAssertTrue(try inbox.load().messages.isEmpty, "the delegator is not told")
        XCTAssertFalse(sink.deliveries.contains { $0.title.contains("turn ended") }, "no desktop notification for a nudge")
        XCTAssertTrue(git.commitQueries.isEmpty, "a nudge reads no git")
        let saved = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertNotNil(saved.unreportedTurnEndNudgedAt)
        XCTAssertFalse(saved.unreportedTurnEndNotified)
    }

    /// The second silent turn, after the nudge, tells the delegator, with the commits the worker made since the
    /// task started, read in the worker's folder: at most five, then how many more.
    @MainActor
    func testTheSecondSilentTurnTellsTheDelegatorWithTheCommitsSinceTheTaskStarted() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let git = ScriptedGit(heads: ["unused"])
        git.commitLog = CommitLog(
            branch: "feat/x",
            commits: (1...5).map { GitCommit(sha: String(repeating: "\($0)", count: 40), subject: "commit \($0)") },
            total: 7)
        let coordinator = makeCoordinator(sink: sink, git: git)
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        let startedAt = try XCTUnwrap(inbox.task(id: task.id)?.startedAt)

        coordinator.store.updateState(id: worker.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 1, "the nudge")
        coordinator.store.updateState(id: worker.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 1, "the delegator is told")
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 0, "and told once")

        let lines = try inbox.load().messages.filter { $0.taskId == task.id }
        XCTAssertEqual(lines.count, 1)
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(line.kind, .completion)
        XCTAssertEqual(line.toAgent, .claude)
        XCTAssertTrue(line.prompt.hasPrefix(
            "[linkC task \(task.shortId)] Codex turn ended without a report again after linkC nudged it; "
                + "the task was started at that point."), line.prompt)
        XCTAssertTrue(line.prompt.contains(
            "Commits on feat/x in \(worker.cwd) since it started: 1111111 commit 1; 2222222 commit 2; 3333333 commit 3; "
                + "4444444 commit 4; 5555555 commit 5; +2 more."), line.prompt)
        XCTAssertEqual(git.commitQueries.map(\.since), [startedAt])
        XCTAssertEqual(git.commitQueries.map(\.limit), [5], "git is asked for no more than the line lists")
        XCTAssertEqual(git.commitQueries.map { ProjectPath.canonical($0.workspace.path) }, [ProjectPath.canonical(worker.cwd)])
        XCTAssertTrue(try XCTUnwrap(inbox.task(id: task.id)).unreportedTurnEndNotified)
        XCTAssertEqual(sink.deliveries.filter { $0.title == "linkC: Codex turn ended" }.count, 1,
                       "the desktop notification fires on the second silent turn only")
    }

    /// A git error is named in the line, not hidden behind "no commits".
    @MainActor
    func testTheSecondSilentTurnNamesAGitErrorInsteadOfTheCommits() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let git = ScriptedGit(heads: ["unused"])
        git.commitsError = LinkCError.process("fatal: not a git repository (or any of the parent directories): .git")
        let coordinator = makeCoordinator(git: git)
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)

        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws)
        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws)

        let line = try XCTUnwrap(inbox.load().messages.first { $0.taskId == task.id }).prompt
        XCTAssertTrue(line.contains("Commits in \(worker.cwd) since it started could not be read: fatal: not a git repository"), line)
        XCTAssertFalse(line.contains("No commits"), line)
    }

    /// A nudge typed into the worker that the inbox then fails to record would leave the task looking un-nudged with
    /// nobody told: the delegator is told now, with the reason.
    @MainActor
    func testANudgeTypedButNotRecordedTellsTheDelegatorNow() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, git: ScriptedGit(heads: ["unused"]))
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: worker.id, to: .finished)
        let failing = InboxStore(workspaceRoot: ws, failureInjector: { [taskId = task.id] id in
            id == taskId ? LinkCError.server("disk full") : nil
        })

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws, inboxStore: failing), 1)

        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: worker.id).last, UnreportedTurnEnd.nudge(for: task))
        let line = try XCTUnwrap(inbox.load().messages.first { $0.taskId == task.id }).prompt
        XCTAssertTrue(line.contains("linkC nudged it but could not record the nudge (disk full), so you are told now"), line)
        let saved = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertNil(saved.unreportedTurnEndNudgedAt)
        XCTAssertTrue(saved.unreportedTurnEndNotified)
        XCTAssertEqual(sink.deliveries.filter { $0.title == "linkC: Codex turn ended" }.count, 1)
    }

    /// One Stop can reach `relayTurnEnd` twice: `checkLimitsAndReroute` calls it when a held reroute's banner has gone,
    /// then `handle` calls it again. The first call nudges and sets the worker going; the second must not take the same
    /// turn as a second silent one and tell the delegator.
    @MainActor
    func testAStopThatEndsAHeldRerouteNudgesOnceAndTellsTheDelegatorNothing() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(git: ScriptedGit(heads: ["unused"]))
        try coordinator.start()
        defer { coordinator.shutdown() }
        let (worker, task) = try await makeWorkerShowingABanner(coordinator, inbox: inbox, state: .working)
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: worker.id), "held: the worker is still working")
        try showCodexScreen("codex-0.159-turn-finished", on: worker.id, of: coordinator)

        coordinator.handle(HookEvent(kind: .stop, linkcSessionId: worker.id, claudeSessionId: "c1", cwd: ws))

        let saved = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(saved.state, .started, "no banner, no reroute")
        XCTAssertNotNil(saved.unreportedTurnEndNudgedAt, "the turn that ended during the hold nudges the worker")
        XCTAssertFalse(saved.unreportedTurnEndNotified, "and the same Stop does not also tell the delegator")
        XCTAssertFalse(try inbox.load().messages.contains { $0.prompt.contains("turn ended without a report") })
    }

    /// A report after the nudge ends it: the next turn end tells no one anything.
    @MainActor
    func testAReportAfterTheNudgeEndsIt() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink, git: ScriptedGit(heads: ["unused"]))
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Build it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: worker.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 1)

        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))

        coordinator.store.updateState(id: worker.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 0)
        XCTAssertFalse(try inbox.load().messages.contains { $0.prompt.contains("turn ended without a report") })
        XCTAssertFalse(sink.deliveries.contains { $0.title.contains("turn ended") })
    }

    /// The line reaches the delegator when the delegator is next idle, which can be a minute after
    /// the turn ended; the task may have started or reported by then. It said "remains delivered"
    /// for a task the inbox already showed as started, so it must say what the task was when the
    /// turn ended, and point at `linkc_get_task` for the state it is in now.
    @MainActor
    func testTheTurnEndLineNamesTheStateAtTurnEndNotOneItMayHaveLeftBeforeItIsRead() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "a task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)

        coordinator.store.updateState(id: session.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: session.id, workspacePath: ws), 1, "the nudge")
        coordinator.store.updateState(id: session.id, to: .finished)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: session.id, workspacePath: ws), 1, "the delegator is told")
        try inbox.markTaskStarted(taskId: task.id)

        let line = try XCTUnwrap(inbox.load().messages.first { $0.taskId == task.id }).prompt
        XCTAssertFalse(line.contains("remains"), "\(line)")
        XCTAssertTrue(line.contains("was delivered at that point"), line)
        XCTAssertTrue(line.contains("linkc_get_task(\"\(task.id)\") shows where it stands now"), line)
        XCTAssertTrue(line.contains("linkc_cancel_task(\"\(task.id)\")"), line)
    }

    /// Test 12b: A completion message delivered to the delegator is never treated as a task and never re-echoed.
    @MainActor
    func testCompletionEchoIsNeverReEchoed() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let claude = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claude.id, to: .ready)
        let echo = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-0000", body: "done by Codex — shipped")
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.load().messages.first { $0.id == echo.id }?.status, .delivered)

        coordinator.store.updateState(id: claude.id, to: .working)
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: claude.id, workspacePath: ws), 0)
        XCTAssertEqual(try inbox.load().messages.count, 1, "no new message may be produced from an echo")
    }

    /// Test 12c: Explicit completion before turn end means no 'ended without report' line.
    @MainActor
    func testExplicitCompletionSuppressesTurnEndLine() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let codex = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: codex.id)
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: codex.id, workspacePath: ws), 0)
        XCTAssertTrue(try inbox.load().messages.isEmpty)
    }

    /// Test 13: sampleAgentStates heartbeats every live non-shell session so presence is truthful.
    @MainActor
    func testSampleAgentStatesHeartbeatsLiveSessions() throws {
        let ws = tempDir.path
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let codex = try coordinator.newSession(cwd: ws, agent: .codex)
        _ = try coordinator.newSession(cwd: ws, agent: .shell)

        coordinator.sampleAgentStates()

        let board = try BlackboardStore(workspaceRoot: ws).load()
        let rec = try XCTUnwrap(board.activeAgents.first { $0.agentKind == .codex })
        XCTAssertEqual(rec.pid, coordinator.terminals.session(id: codex.id)?.processId)
        XCTAssertGreaterThan(rec.pid, 0)
        XCTAssertFalse(board.activeAgents.contains { $0.agentKind == .shell })
    }

    // MARK: - Verification

    private let base40 = String(repeating: "b", count: 40)
    private let sha40 = String(repeating: "d", count: 40)

    private func verification() -> Verification {
        Verification(branch: "task/x", baseSha: base40, command: "./check.sh", testPaths: ["check.sh"])
    }

    /// A verified task moved through its gate and delivery to `reported`.
    private func reportedVerifiedTask(_ inbox: InboxStore, status: String = "done") throws -> TaskRecord {
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        try inbox.resolveGate(taskId: task.id, verdict: .fixture(passed: true, sha: base40, exit: 1))
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: status, summary: "did it", sha: status == "done" ? sha40 : nil))
        return try XCTUnwrap(inbox.task(id: task.id))
    }

    /// The outcome lines the delegator received for `task`.
    private func lines(_ inbox: InboxStore, _ task: TaskRecord) throws -> [String] {
        try inbox.load().messages.filter { $0.taskId == task.id && $0.kind == .completion }.map(\.prompt)
    }

    @MainActor
    func testGateRedQueuesTheTaskSilently() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(gate: .fixture(passed: true, sha: base40, exit: 1))
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let queued = try await waitUntil { (try? inbox.task(id: task.id))?.state == .queued }
        XCTAssertTrue(queued)
        XCTAssertEqual(verifier.calls, ["gate \(tempDir.lastPathComponent)"])
        XCTAssertEqual(try inbox.task(id: task.id)?.gate?.exitStatus, 1)
        XCTAssertTrue(try lines(inbox, task).isEmpty, "a red gate sends nothing")
    }

    @MainActor
    func testGateRefusalCancelsWithOneLine() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let reason = "tests already pass at bbbbbbb; brief refused"
        let coordinator = makeCoordinator(verifier: ScriptedVerifier(gate: .fixture(passed: false, sha: base40, exit: 0, reason: reason)))
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let cancelled = try await waitUntil { (try? inbox.task(id: task.id))?.state == .cancelled }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try inbox.task(id: task.id)?.cancelReason, reason)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] cancelled — \(reason)"])
    }

    @MainActor
    func testVerifiedPassMovesToDoneAndTheLineCarriesTheWorkersReport() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(verify: .fixture(passed: true, sha: sha40, exit: 0))
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let done = try await waitUntil { (try? inbox.task(id: task.id))?.state == .done }
        XCTAssertTrue(done)
        XCTAssertEqual(verifier.calls, ["verify ddddddd"])
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] done — verified at ddddddd\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testVerifiedFailureCarriesTheReason() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let reason = "tests failed at ddddddd (exit 1)"
        let coordinator = makeCoordinator(verifier: ScriptedVerifier(verify: .fixture(passed: false, sha: sha40, exit: 1, reason: reason)))
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let failed = try await waitUntil { (try? inbox.task(id: task.id))?.state == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(try inbox.task(id: task.id)?.verdict?.reason, reason)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] failed — \(reason)\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testUnverifiedReportSettlesWithoutARun() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Plain", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "did it"))

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .done)
        XCTAssertTrue(verifier.calls.isEmpty)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] done (unverified)\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testWorkerFailureSettlesWithoutARun() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox, status: "failed")

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let settled = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(settled.state, .failed)
        XCTAssertEqual(settled.verdict?.reason, "worker reported failure")
        XCTAssertTrue(verifier.calls.isEmpty)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] failed — worker reported failure\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testReportWithoutShaFailsWithoutARun() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)
        // reportTask refuses this shape; a hand-edited inbox.json can still contain it.
        var raw = try inbox.load()
        let idx = try XCTUnwrap(raw.tasks.firstIndex { $0.id == task.id })
        raw.tasks[idx].report = TaskReport(status: "done", summary: "did it")
        try inbox.saveRaw(raw)

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .failed)
        XCTAssertTrue(verifier.calls.isEmpty)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] failed — report is missing its sha\n<report from=\"codex\">\ndid it\n</report>"])
    }

    /// `linkc_ask` promises the answer comes back to the asker: it arrives under the outcome line, whole.
    @MainActor
    func testAQuestionsAnswerArrivesInAReportBlock() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Where do refunds post?", files: [], isQuestion: true)
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        try inbox.reportTask(taskId: task.id, report: TaskReport(
            status: "done", summary: "In Ledger.swift:88, as two entries.\nEvidence: LedgerTests.testRefundPostsBothSides."))

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .done)
        XCTAssertTrue(verifier.calls.isEmpty)
        XCTAssertEqual(try lines(inbox, task), ["""
        [linkC task \(task.shortId)] done (unverified)
        <report from="codex">
        In Ledger.swift:88, as two entries.
        Evidence: LedgerTests.testRefundPostsBothSides.
        </report>
        """])
    }

    @MainActor
    func testRunsAreSerializedPerWorkspace() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(hold: true)
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let first = try inbox.createTask(from: .claude, to: .codex, prompt: "First", files: [], verification: verification())
        let second = try inbox.createTask(from: .claude, to: .codex, prompt: "Second", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let one = try await waitUntil { verifier.calls.count == 1 }
        XCTAssertTrue(one)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(verifier.calls.count, 1, "a second run in the same workspace must wait")

        verifier.release()
        let firstQueued = try await waitUntil { (try? inbox.task(id: first.id))?.state == .queued }
        XCTAssertTrue(firstQueued)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let two = try await waitUntil { verifier.calls.count == 2 }
        XCTAssertTrue(two)
        verifier.release()
        let secondQueued = try await waitUntil { (try? inbox.task(id: second.id))?.state == .queued }
        XCTAssertTrue(secondQueued)
    }

    @MainActor
    func testAtMostTwoRunsAtOnce() async throws {
        let verifier = ScriptedVerifier(hold: true)
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        var workspaces: [(path: String, inbox: InboxStore)] = []
        for name in ["w1", "w2", "w3"] {
            let path = tempDir.appendingPathComponent(name).path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let inbox = InboxStore(workspaceRoot: path)
            _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Task in \(name)", files: [], verification: verification())
            workspaces.append((path, inbox))
        }

        for w in workspaces { coordinator.launchVerifications(workspacePath: w.path, inboxStore: w.inbox) }
        let two = try await waitUntil { verifier.calls.count == 2 }
        XCTAssertTrue(two)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(verifier.calls.count, AppCoordinator.maxConcurrentVerifications)
        XCTAssertEqual(coordinator.verificationsInFlight.count, AppCoordinator.maxConcurrentVerifications, "the cap counts runs")
        XCTAssertEqual(coordinator.verificationWaiters.count, 1, "the third waits, and a wait is not a run")
        // Whichever of the three the race left without room.
        let refused = try XCTUnwrap(coordinator.verificationWaiters.keys.first)
        XCTAssertEqual(coordinator.verificationWaiters[refused]?.looked, true, "it was refused for room, which is a look")
        XCTAssertFalse(coordinator.verificationHoldsCheckout(refused, rawPath: refused),
                       "a start refused for room owns nothing: nothing runs there")

        // The third starts by itself when a run ends: it holds the repository already and is only waiting for room.
        verifier.release()
        let three = try await waitUntil { verifier.calls.count == 3 }
        XCTAssertTrue(three)
        verifier.release()
        let finished = try await waitUntil { coordinator.verificationsInFlight.isEmpty && coordinator.verificationWaiters.isEmpty }
        XCTAssertTrue(finished)
    }

    /// A wait that is refused for room has had its look at the lock: nothing runs in its workspace, so a brief
    /// for it is delivered while the cap is full, and not held back until a run elsewhere ends.
    @MainActor
    func testARefusedStartDoesNotKeepABriefOutOfItsWorkspace() async throws {
        let verifier = ScriptedVerifier(hold: true)
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown(); verifier.release() }
        var full: [(path: String, inbox: InboxStore)] = []
        for name in ["w1", "w2"] {
            let path = tempDir.appendingPathComponent(name).path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let inbox = InboxStore(workspaceRoot: path)
            _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Task in \(name)", files: [], verification: verification())
            full.append((path, inbox))
        }
        let third = tempDir.appendingPathComponent("w3").path
        try FileManager.default.createDirectory(atPath: third, withIntermediateDirectories: true)
        let inbox = InboxStore(workspaceRoot: third)
        let idle = try coordinator.newSession(cwd: third, agent: .codex, mode: .new, tier: .standard)
        coordinator.store.updateState(id: idle.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: idle.id)
        _ = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "needs a gate", files: [], verification: verification())
        let brief = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "plain brief", files: [])

        // All three start in one tick, as three workspaces do. The third asks once the other two have the room.
        verifier.ask(last: "w3", after: 2)
        for w in full { coordinator.launchVerifications(workspacePath: w.path, inboxStore: w.inbox) }
        coordinator.launchVerifications(workspacePath: third, inboxStore: inbox)
        let two = try await waitUntil { verifier.calls.count == 2 && verifier.startedWaits == 3 }
        XCTAssertTrue(two)
        let refused = try await waitUntil { coordinator.verificationWaiters[ProjectPath.canonical(third)]?.looked == true }
        XCTAssertTrue(refused, "the third had its look at the lock")
        XCTAssertEqual(coordinator.verificationsInFlight.count, AppCoordinator.maxConcurrentVerifications)
        XCTAssertEqual(coordinator.verificationWaiters.count, 1, "the third still waits for room")

        coordinator.processPendingMessages(workspacePath: third)

        let delivered = try await waitUntil { (try? inbox.task(id: brief.id))?.state == .delivered }
        XCTAssertTrue(delivered, "nothing runs in the third workspace, so its brief is delivered with the cap full")
    }

    /// The task behind a wait can end between two sweeps (cancelled from another process, expired): a wait
    /// that then gets the repository must not start a run for it.
    @MainActor
    func testATaskThatEndedBeforeItsWaitGotTheRepositoryStartsNoRun() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)

        // No sweep in between: the wait is not told, and finds the repository free.
        try inbox.cancelTask(taskId: task.id, reason: "scope changed")
        verifier.holdRepository(by: nil)

        let ended = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(ended, "the wait ended instead of starting")
        XCTAssertEqual(verifier.calls, [], "no run for a task that no longer wants one")
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty)
        let cleared = try await waitUntil { coordinator.verificationWaiters.isEmpty }
        XCTAssertTrue(cleared)
    }

    /// A wait outlives its coordinator only if nobody ends it: when the coordinator is gone it is told to stop
    /// at its next ask, instead of asking for as long as it lives.
    @MainActor
    func testAWaitWhoseCoordinatorIsGoneEnds() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        weak var gone: AppCoordinator?
        do {
            let coordinator = makeCoordinator(verifier: verifier)
            gone = coordinator
            _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
            coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
            let waiting = try await waitUntil { verifier.waitingCount >= 1 }
            XCTAssertTrue(waiting)
        }
        try XCTSkipIf(gone != nil, "the coordinator is kept alive by something else; there is no orphan to observe")

        verifier.holdRepository(by: nil)

        let ended = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(ended, "the orphaned wait ended")
        XCTAssertEqual(verifier.calls, [], "and ran nothing")
    }

    /// A run that ends clears its own slot only: the slot may already be another task's.
    @MainActor
    func testFinishingARunLeavesAnotherTasksSlotAlone() throws {
        let ws = tempDir.path
        let norm = ProjectPath.canonical(ws)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.verificationsInFlight[norm] = "another-task"
        coordinator.finishVerification(of: task, verdict: .fixture(passed: true, exit: 1), workspacePath: ws)
        XCTAssertEqual(coordinator.verificationsInFlight[norm], "another-task", "not this task's slot")

        coordinator.verificationsInFlight[norm] = task.id
        coordinator.finishVerification(of: task, verdict: .fixture(passed: true, exit: 1), workspacePath: ws)
        XCTAssertNil(coordinator.verificationsInFlight[norm], "its own slot is cleared")
    }

    /// What a wait is told when it asks to start: yes, not now (no room), or never (nobody wants it).
    @MainActor
    func testAWaitIsToldToStartNotNowOrNever() async throws {
        let ws = tempDir.path
        let norm = ProjectPath.canonical(ws)
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let id = try XCTUnwrap(coordinator.verificationWaiters[norm]?.id)

        XCTAssertEqual(coordinator.beginVerification(id: UUID(), of: task, workspacePath: ws), .stop, "not the wait this workspace has")

        coordinator.verificationsInFlight["/elsewhere-1"] = "a"
        coordinator.verificationsInFlight["/elsewhere-2"] = "b"
        XCTAssertEqual(coordinator.beginVerification(id: id, of: task, workspacePath: ws), .notNow, "the cap is full")
        XCTAssertEqual(coordinator.verificationWaiters[norm]?.looked, true, "and the wait has looked")
        coordinator.verificationsInFlight.removeAll()

        XCTAssertEqual(coordinator.beginVerification(id: id, of: task, workspacePath: ws), .start)
        XCTAssertEqual(coordinator.verificationsInFlight[norm], task.id)
        XCTAssertNil(coordinator.verificationWaiters[norm])
    }

    /// A verification owns the checkout while it runs: it executes the delegator's command and
    /// then requires HEAD and a clean tree to still match the reported sha. Delivering another
    /// brief into that same working copy mid-run corrupts the verdict — but only while the run
    /// is actually in flight. Both halves matter: withheld during the run, and not stuck once it
    /// ends. Without `waitForPasteReady` here, the task would be withheld because the session
    /// had not yet negotiated bracketed paste, whatever the verification hold did — a hold this
    /// test deleted still passed 9 of 9.
    @MainActor
    func testNoTaskIsDeliveredWhileAVerificationIsInFlight() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(hold: true)
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown(); verifier.release() }

        // Two idle sessions: once the run ends, the gated task and the plain brief can each be
        // delivered without competing for the same one.
        let idle = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new, tier: .standard)
        coordinator.store.updateState(id: idle.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: idle.id)
        let idle2 = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new, tier: .standard)
        coordinator.store.updateState(id: idle2.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: idle2.id)

        // One task needing a gate, and one already queued and deliverable.
        _ = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "needs a gate", files: [],
                                 verification: Verification(branch: "main", baseSha: String(repeating: "a", count: 40),
                                                            command: "true", testPaths: ["t"]))
        let deliverable = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "plain brief", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        let gateStarted = try await waitUntil { verifier.calls.count == 1 }
        XCTAssertTrue(gateStarted)

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: deliverable.id)?.state, .queued,
                       "nothing may be injected into a checkout under verification")

        verifier.release()
        let drained = try await waitUntil { coordinator.verificationsInFlight.isEmpty }
        XCTAssertTrue(drained, "the run must finish once released")

        coordinator.processPendingMessages(workspacePath: ws)
        let delivered = try await waitUntil { (try? inbox.task(id: deliverable.id))?.state == .delivered }
        XCTAssertTrue(delivered, "once the run ends, the withheld brief must be delivered")
    }

    /// The verification hold in `dispatchMessages` must only withhold a brief — a completion
    /// line and a cancel notice ("cancelled: ... Stop work on it.", itself a `.completion`-kind
    /// row) never touch the tree a run is measuring, and must still reach a worker that is
    /// already editing it. Only the legacy `.task` message row — a brief delivered outside the
    /// TaskRecord path — needs to wait.
    @MainActor
    func testCompletionAndCancelNoticeAreDeliveredDuringAVerificationWhileABriefIsHeld() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)

        let completion = try inbox.enqueue(from: .claude, to: .codex, kind: .completion, taskId: "abcdef12-0000",
                                            body: "done — verified at abc1234")
        let cancelNotice = try inbox.enqueue(from: .claude, to: .codex, kind: .completion, taskId: "abcdef12-0001",
                                              body: "cancelled: scope changed. Stop work on it.")
        var seeded = try inbox.load()
        seeded.messages.append(PendingMessage(id: "legacy-brief", fromAgent: .claude, toAgent: .codex,
                                               prompt: "Old style brief", status: .queued, kind: .task))
        try inbox.saveRaw(seeded)

        // A verification is in flight for this workspace (for some other task entirely).
        coordinator.verificationsInFlight[ws] = "some-other-task-id"
        coordinator.dispatchMessages(workspacePath: ws, inboxStore: inbox)

        let afterTick = try inbox.load()
        XCTAssertEqual(afterTick.messages.first { $0.id == completion.id }?.status, .delivered,
                       "a completion line must reach its session even while a verification runs")
        XCTAssertEqual(afterTick.messages.first { $0.id == cancelNotice.id }?.status, .delivered,
                       "a cancel notice must reach its session even while a verification runs")
        XCTAssertEqual(afterTick.messages.first { $0.id == "legacy-brief" }?.status, .queued,
                       "a legacy brief must still wait for the run to end")

        let injected = try await waitUntil {
            coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 20).contains("Stop work on it") ?? false
        }
        XCTAssertTrue(injected, "the cancel notice text must actually reach the terminal")
    }

    // MARK: A repository another run holds

    /// A verification waits for its repository off to the side: the workspace's slot stays free for as long as
    /// the wait lasts, and the task says who is in the way.
    @MainActor
    func testAVerificationWaitingForTheRepositoryTakesNoSlotAndNamesTheHolder() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 && coordinator.verificationWaiters.values.first?.heldBy != nil }
        XCTAssertTrue(waiting, "the wait is polling and has seen the holder")
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.verificationHeldBy, "4242 (swift test)", "the task says who holds the repository")
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty, "the wait holds no slot")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .gating, "the task still waits for its gate")
        XCTAssertTrue(try lines(inbox, task).isEmpty, "the delegator is told nothing: it is not a failure")
        XCTAssertEqual(verifier.calls, [], "nothing ran")
    }

    /// The point of not taking the slot: a queued task is still delivered by the whole tick while another
    /// task's verification waits for a held repository. Driven through `processPendingMessages`, in the order
    /// the tick runs its phases.
    @MainActor
    func testATaskIsStillDeliveredWhileAVerificationWaitsForTheRepository() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)
        let verified = try inbox.createTask(from: .claude, to: .claude, prompt: "Make check pass", files: [], verification: verification())
        let plain = try inbox.createTask(from: .claude, to: .codex, prompt: "Plain work", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        let waiting = try await waitUntil { coordinator.verificationWaiters.values.first?.looked == true }
        XCTAssertTrue(waiting, "the verification waits for the repository")
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: plain.id)?.state, .delivered, "delivery went on while the verification waited")
        XCTAssertEqual(try inbox.task(id: verified.id)?.state, .gating)
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty)
        let injected = try await waitUntil {
            coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 20).contains("[linkC task \(plain.shortId)") ?? false
        }
        XCTAssertTrue(injected, "the brief reached the worker")
    }

    /// Until its first look at the lock, a wait is only starting: a free repository is taken within moments,
    /// and a brief delivered in between would be the first thing the run finds changed.
    @MainActor
    func testNoTaskIsDeliveredBeforeAWaitHasLookedAtTheLockButIsOnceItFoundItHeld() async throws {
        let ws = tempDir.path
        let norm = ProjectPath.canonical(ws)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)
        let plain = try inbox.createTask(from: .claude, to: .codex, prompt: "Plain work", files: [])
        let attempt = Task {}
        coordinator.verificationWaiters[norm] = VerificationWaiter(id: UUID(), taskId: "waiting-task", attempt: attempt)

        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: plain.id)?.state, .queued, "the wait has not looked yet")

        coordinator.verificationWaitFoundHeld(id: coordinator.verificationWaiters[norm]!.id, workspacePath: ws, by: nil)
        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: plain.id)?.state, .delivered, "it found the repository held: it owns nothing")
    }

    /// A gate that could not take the lock at all ends with a verdict, and its wait with it.
    @MainActor
    func testAGateThatCouldNotTakeTheLockEndsItsWaitWithItsVerdict() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.failToLock("gate failed: could not take the repository lock: the lock file cannot be opened")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let cancelled = try await waitUntil { (try? inbox.task(id: task.id))?.state == .cancelled }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try inbox.task(id: task.id)?.cancelReason, "gate failed: could not take the repository lock: the lock file cannot be opened")
        XCTAssertTrue(coordinator.verificationWaiters.isEmpty, "no wait is left behind")
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty)
    }

    /// Once the repository is free the verification starts on its own, with no sweep in between; the
    /// note goes with the verdict.
    @MainActor
    func testAWaitingVerificationStartsOnItsOwnOnceTheRepositoryIsFree() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(gate: .fixture(passed: true, sha: base40, exit: 1))
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { coordinator.verificationWaiters.values.first?.heldBy != nil }
        XCTAssertTrue(waiting)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.verificationHeldBy, "4242 (swift test)")

        verifier.holdRepository(by: nil)

        let queued = try await waitUntil { (try? inbox.task(id: task.id))?.state == .queued }
        XCTAssertTrue(queued, "the gate ran and passed with no further sweep")
        XCTAssertEqual(verifier.calls, ["gate \(tempDir.lastPathComponent)"])
        XCTAssertNil(try inbox.task(id: task.id)?.verificationHeldBy, "the verdict took the note with it")
        XCTAssertTrue(coordinator.verificationWaiters.isEmpty)
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty)
    }

    /// The note goes when the run starts, not when it ends: a run that takes minutes does not carry
    /// "held by" for minutes. The sweep after the start clears it.
    @MainActor
    func testTheHoldersNoteIsClearedOnceTheRunHasStarted() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(hold: true)
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown(); verifier.release() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { coordinator.verificationWaiters.values.first?.heldBy != nil }
        XCTAssertTrue(waiting)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.verificationHeldBy, "4242 (swift test)")

        verifier.holdRepository(by: nil)
        let running = try await waitUntil { verifier.calls.count == 1 }
        XCTAssertTrue(running, "the run started and is parked")
        XCTAssertEqual(coordinator.verificationsInFlight[ProjectPath.canonical(ws)], task.id, "it took the slot when it started")
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertNil(try inbox.task(id: task.id)?.verificationHeldBy, "cleared while the run is still going")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .gating)
    }

    /// The expiry the wait is bounded by: a gate that never gets the repository still ends, and its wait with it.
    @MainActor
    func testAGateThatNeverGetsTheRepositoryExpiresAfterSixtyMinutesAndItsWaitStops() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Old gate", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)
        var raw = try inbox.load()
        raw.tasks[0] = TaskRecord(id: task.id, fromAgent: .claude, toAgent: .codex, prompt: "Old gate", state: .gating,
                                  createdAt: Date().addingTimeInterval(-61 * 60), verification: verification(),
                                  verificationHeldBy: "4242 (swift test)")
        try inbox.saveRaw(raw)

        coordinator.processPendingMessages(workspacePath: ws)

        let expired = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(expired.state, .expired)
        XCTAssertEqual(expired.cancelReason, "gate did not run within 60m")
        XCTAssertTrue(coordinator.verificationWaiters.isEmpty, "its wait was ended")
        let stopped = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(stopped, "and the attempt itself was cancelled")
    }

    @MainActor
    func testACancelledTasksWaitStops() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)

        try inbox.cancelTask(taskId: task.id, reason: "scope changed")
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertTrue(coordinator.verificationWaiters.isEmpty)
        let stopped = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(stopped)
        XCTAssertEqual(verifier.calls, [], "nothing ever ran")
    }

    @MainActor
    func testShuttingDownStopsTheWaits() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)

        coordinator.shutdown()

        XCTAssertTrue(coordinator.verificationWaiters.isEmpty)
        let stopped = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(stopped)
    }

    /// A workspace the app no longer watches (no session, no project in the sidebar, no MCP server) has nobody to
    /// look at its tasks, so a wait there would go on for ever.
    @MainActor
    func testTheSweepEndsTheWaitOfAWorkspaceNobodyWatchesAnymore() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)

        await coordinator.runSweepTickForTests()

        XCTAssertTrue(coordinator.verificationWaiters.isEmpty)
        let stopped = try await waitUntil { verifier.stoppedWaits == 1 }
        XCTAssertTrue(stopped)
    }

    @MainActor
    func testTheSweepKeepsTheWaitOfAWorkspaceThatHasASession() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        _ = try coordinator.newSession(cwd: ws, agent: .codex)
        _ = try inbox.createTask(from: .claude, to: .claude, prompt: "Make check pass", files: [], verification: verification())
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(coordinator.verificationWaiters.count, 1)
        XCTAssertEqual(verifier.stoppedWaits, 0)
    }

    /// One wait per workspace, for its oldest task: a second sweep does not start a second one.
    @MainActor
    func testAWorkspaceWaitsForOneVerificationAtATime() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier()
        verifier.holdRepository(by: "4242 (swift test)")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let older = try inbox.createTask(from: .claude, to: .codex, prompt: "First", files: [], verification: verification())
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Second", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(coordinator.verificationWaiters.count, 1)
        XCTAssertEqual(coordinator.verificationWaiters.values.first?.taskId, older.id, "the oldest waits first")
        let waiting = try await waitUntil { verifier.waitingCount >= 1 }
        XCTAssertTrue(waiting)
        XCTAssertEqual(verifier.startedWaits, 1, "one attempt was started")
    }

    /// A report that waits to be verified is not left behind either: nothing fails, the verdict comes later.
    @MainActor
    func testAReportedTaskWaitsForTheRepositoryAndIsVerifiedWhenItIsFree() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(verify: .fixture(passed: true, sha: sha40, exit: 0))
        verifier.holdRepository(by: "another run")
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let waiting = try await waitUntil { coordinator.verificationWaiters.values.first?.heldBy == "another run" }
        XCTAssertTrue(waiting)
        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.verificationHeldBy, "another run")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .reported, "it is still waiting for its verdict")
        XCTAssertTrue(try lines(inbox, task).isEmpty)
        verifier.holdRepository(by: nil)

        let done = try await waitUntil { (try? inbox.task(id: task.id))?.state == .done }
        XCTAssertTrue(done)
    }

    @MainActor
    func testGatingTaskExpiresAfterSixtyMinutes() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Old gate", files: [], verification: verification())
        var raw = try inbox.load()
        raw.tasks[0] = TaskRecord(id: task.id, fromAgent: .claude, toAgent: .codex, prompt: "Old gate", state: .gating,
                                  createdAt: Date().addingTimeInterval(-61 * 60), verification: verification())
        try inbox.saveRaw(raw)

        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)

        let expired = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(expired.state, .expired)
        XCTAssertEqual(expired.cancelReason, "gate did not run within 60m")
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] expired — gate did not run within 60m"])
    }

    /// A gate may legitimately run for its whole timeout, and may have queued behind another
    /// run. Expiring it mid-flight tells the delegator the gate never ran and then throws the
    /// real verdict away.
    @MainActor
    func testAGateInFlightIsNotExpired() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let gateStarted = expectation(description: "gate started")
        let release = expectation(description: "released")
        let coordinator = makeCoordinator(verifier: BlockingVerifier(started: gateStarted, release: release))
        defer { coordinator.shutdown(); release.fulfill() }

        let task = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "needs a gate", files: [],
                                        verification: Verification(branch: "main", baseSha: String(repeating: "a", count: 40),
                                                                   command: "true", testPaths: ["t"]))
        coordinator.processPendingMessages(workspacePath: ws)
        await fulfillment(of: [gateStarted], timeout: 5)

        // Age the row past the expiry window while its gate is still running.
        var raw = try inbox.load()
        if let i = raw.tasks.firstIndex(where: { $0.id == task.id }) {
            raw.tasks[i] = raw.tasks[i].with(createdAt: Date().addingTimeInterval(-2 * 3600))
        }
        try inbox.saveRaw(raw)

        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .gating, "an in-flight gate is not stale")
    }

    /// The queued-expiry clock must start when a task actually enters `.queued`, not at
    /// `createdAt` — a task that spent most of an hour `.gating` used to have that time count
    /// against its delivery window too, expiring it the instant its gate passed.
    @MainActor
    func testAQueuedTaskIsNotExpiredUsingTimeItSpentGating() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "long gate", files: [], verification: verification())
        var raw = try inbox.load()
        let idx = try XCTUnwrap(raw.tasks.firstIndex { $0.id == task.id })
        raw.tasks[idx] = raw.tasks[idx].with(createdAt: Date().addingTimeInterval(-65 * 60))
        try inbox.saveRaw(raw)

        // The gate passes now — the task enters `.queued` this instant, 65 minutes after it was
        // created but with none of that time actually spent queued.
        try inbox.resolveGate(taskId: task.id, verdict: .fixture(passed: true, sha: base40, exit: 1))

        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued,
                       "a task must not be expired using time it spent gating, before it ever queued")
    }

    @MainActor
    func testReportedTaskSurvivesAssigneeExitButNotItsLease() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox) // its session "worker" does not exist

        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .reported, "a worker may exit after reporting")

        var raw = try inbox.load()
        let idx = try XCTUnwrap(raw.tasks.firstIndex { $0.id == task.id })
        raw.tasks[idx].leaseExpiresAt = Date().addingTimeInterval(-1)
        try inbox.saveRaw(raw)
        coordinator.expireTasks(workspacePath: ws, inboxStore: inbox)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .expired)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] expired — lease lapsed before verification\n<report from=\"codex\">\ndid it\n</report>"],
                       "the worker did report, so its summary goes with the expiry")
    }

    /// A worker's own failure report must settle the task with that reason, even when the lease
    /// happened to lapse before the tick got around to it — `expireTasks` on its own would call
    /// this "lease lapsed before verification" instead (see the previous test), discarding the
    /// real reason. A full tick must settle what it can before expiring anything.
    @MainActor
    func testAFullTickSettlesAReportBeforeALapsedLeaseCanExpireIt() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox, status: "failed") // its session "worker" does not exist

        var raw = try inbox.load()
        let idx = try XCTUnwrap(raw.tasks.firstIndex { $0.id == task.id })
        raw.tasks[idx].leaseExpiresAt = Date().addingTimeInterval(-1)
        try inbox.saveRaw(raw)

        coordinator.processPendingMessages(workspacePath: ws)

        let final = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(final.state, .failed, "the worker's own report must settle it, not a lapsed lease")
        XCTAssertEqual(final.verdict?.reason, "worker reported failure")
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] failed — worker reported failure\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testVerdictForAnEndedTaskIsDropped() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(verify: .fixture(passed: true, sha: sha40, exit: 0), hold: true)
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)
        let running = try await waitUntil { verifier.calls.count == 1 }
        XCTAssertTrue(running)
        try inbox.cancelTask(taskId: task.id, reason: "scope changed")
        verifier.release()
        let finished = try await waitUntil { coordinator.verificationsInFlight.isEmpty }
        XCTAssertTrue(finished)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled)
        XCTAssertNil(try inbox.task(id: task.id)?.verdict)
        XCTAssertTrue(try lines(inbox, task).isEmpty, "a dropped verdict sends nothing")
    }

    /// `AppCoordinator` is @MainActor; `finishVerification` used to record the verdict with
    /// `InboxStore`'s default 5s timeout, which would block the whole UI on a contended lock the
    /// same way every other relay call already avoids.
    @MainActor
    func testFinishVerificationDoesNotBlockTheMainActorOnAContendedLock() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        let lockPath = tempDir.appendingPathComponent(".linkc/.inbox.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        XCTAssertGreaterThan(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer { flock(fd, LOCK_UN); close(fd) }

        let start = Date()
        coordinator.finishVerification(of: task, verdict: .fixture(passed: true, sha: sha40, exit: 0), workspacePath: ws)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.5, "a contended lock must not block the main actor for anywhere near the store's default 5s timeout")
    }

    /// A verifier that reports a pass with no sha must not render an empty one silently — that
    /// would claim a commit that doesn't exist.
    @MainActor
    func testAPassedVerdictWithNoShaRendersExplicitlyRatherThanSilently() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(verifier: ScriptedVerifier())
        defer { coordinator.shutdown() }
        let task = try reportedVerifiedTask(inbox)

        coordinator.finishVerification(of: task, verdict: .fixture(passed: true, sha: nil, exit: 0), workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .done)
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] done — verified (no sha)\n<report from=\"codex\">\ndid it\n</report>"])
    }

    @MainActor
    func testDeliveryFrameNamesBranchCommandAndProtectedTests() {
        let verified = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "Make check pass", verification: verification())
        let frame = AppCoordinator.deliveryFrame(for: verified)
        XCTAssertTrue(frame.hasPrefix("[linkC task \(verified.shortId) from Claude Code]\n<instructions>\n"))
        XCTAssertTrue(frame.contains("<task>\nMake check pass\n</task>"))
        XCTAssertTrue(frame.contains("2. Work on branch task/x. linkC checks your work by running `./check.sh` at the commit you report, so do not modify: check.sh.\n"))
        XCTAssertTrue(frame.contains("linkc_complete_task(\"\(verified.id)\", status, summary, sha)"))

        let plain = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "Plain")
        let plainFrame = AppCoordinator.deliveryFrame(for: plain)
        XCTAssertFalse(plainFrame.contains("Work on branch"))
        XCTAssertTrue(plainFrame.contains("linkc_complete_task(\"\(plain.id)\", status, summary)"),
                       "an unverified task must not ask for a sha a non-git worker may have no way to give")
        XCTAssertFalse(plainFrame.contains(", status, summary, sha)"))
    }

    /// The copy made for a new agent keeps its verification and the gate it already passed. It
    /// is not gated again: HEAD has moved and the tree may hold the first worker's partial work.
    @MainActor
    func testRerouteOfAVerifiedTaskKeepsItsVerificationAndGate() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(
            banner: "Rate limit reached. Please try again later.", verifier: ScriptedVerifier()
        )
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .working) // busy, so the copy waits in the queue
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Make check pass", files: [], verification: verification())
        try inbox.resolveGate(taskId: original.id, verdict: .fixture(passed: true, sha: base40, exit: 1))
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let gated = try XCTUnwrap(inbox.task(id: original.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .codex)
        XCTAssertEqual(copy.state, .queued, "the copy skips the gate")
        XCTAssertEqual(copy.verification, original.verification)
        XCTAssertNotNil(copy.gate)
        XCTAssertEqual(copy.gate, gated.gate)
        XCTAssertTrue(coordinator.verificationsInFlight.isEmpty, "no gate runs for the copy")
        XCTAssertTrue(AppCoordinator.deliveryFrame(for: copy).contains("Work on branch"))
    }

    /// A rerouted copy keeps its delegator's session, so the copy's notices still go to that session
    /// and a delegator that is a linkC session is not taken for one outside linkC.
    @MainActor
    func testARerouteCopyKeepsItsDelegatorsSession() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(banner: "Rate limit reached. Please try again later.")
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .working) // busy, so the copy waits in the queue
        let original = try inbox.createTask(from: .cursor, to: .claude, fromSessionId: "DELEGATOR", prompt: "Carry on", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.fromSessionId, "DELEGATOR")
    }

    /// The copy is the same work from the same sender: it keeps the context and the output format the
    /// sender gave, so the second worker is briefed as the first was.
    @MainActor
    func testARerouteCopyKeepsItsContextAndOutputFormat() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(banner: "Rate limit reached. Please try again later.")
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .working) // busy, so the copy waits in the queue
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Carry on", files: [],
                                            context: "The parser drops a token.", outputFormat: "Name the cause first.")
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.context, "The parser drops a token.")
        XCTAssertEqual(copy.outputFormat, "Name the cause first.")
        let frame = AppCoordinator.deliveryFrame(for: copy)
        XCTAssertTrue(frame.contains("<context>\nThe parser drops a token.\n</context>"), frame)
        XCTAssertTrue(frame.contains("<output_format>\nName the cause first.\n\nReport with linkc_complete_task."), frame)
    }

    /// The copy runs in the same worktree as the task it replaces, and says so.
    @MainActor
    func testARerouteCopyKeepsItsWorktree() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(banner: "Rate limit reached. Please try again later.")
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .working) // busy, so the copy waits in the queue
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Carry on", files: [],
                                            worktreePath: ws)
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.worktreePath, ws)
    }

    /// The cancelled original says where its work went, so a message addressed to it can name the copy.
    @MainActor
    func testARerouteRecordsItsCopyOnTheCancelledOriginal() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = try makeLimitedClaudeCoordinator(banner: "Rate limit reached. Please try again later.")
        defer { coordinator.shutdown() }

        let source = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: source.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: peer.id, to: .working)
        let original = try inbox.createTask(from: .cursor, to: .claude, prompt: "Carry on", files: [])
        try inbox.markTaskDelivered(taskId: original.id, sessionId: source.id)

        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: source.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady, "the mock agent never printed its banner")
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: source.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        let cancelled = try XCTUnwrap(inbox.task(id: original.id))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.reroutedTo, copy.id)
        XCTAssertNil(copy.reroutedTo)
    }

    /// Only a hand-edited inbox holds a gating task with no verification. It is cancelled with
    /// one line and never blocks the other runs in its workspace.
    @MainActor
    func testGatingTaskWithoutVerificationIsCancelledAndDoesNotBlockTheWorkspace() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let verifier = ScriptedVerifier(gate: .fixture(passed: true, sha: base40, exit: 1))
        let coordinator = makeCoordinator(verifier: verifier)
        defer { coordinator.shutdown() }
        let broken = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "Hand edited", state: .gating,
                                createdAt: Date().addingTimeInterval(-60))
        try inbox.saveRaw(Inbox(workspacePath: ws, tasks: [broken]))
        let valid = try inbox.createTask(from: .claude, to: .codex, prompt: "Make check pass", files: [], verification: verification())

        coordinator.launchVerifications(workspacePath: ws, inboxStore: inbox)

        let cancelled = try XCTUnwrap(inbox.task(id: broken.id))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.cancelReason, "gate failed: task has no verification")
        XCTAssertEqual(try lines(inbox, broken), ["[linkC task \(broken.shortId)] cancelled — gate failed: task has no verification"])
        let gated = try await waitUntil { (try? inbox.task(id: valid.id))?.state == .queued }
        XCTAssertTrue(gated, "the valid task behind it is gated")
        XCTAssertEqual(verifier.calls, ["gate \(tempDir.lastPathComponent)"])
    }

    // MARK: - End to end: MCP, relay, real git, a real login shell

    /// A repository whose check.sh fails until marker.txt exists, committed on branch task/x.
    private func makeCheckRepo() throws -> URL {
        let repo = tempDir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let check = repo.appendingPathComponent("check.sh")
        try "#!/bin/sh\ntest -f marker.txt\n".write(to: check, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: check.path)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["add", "check.sh"], in: repo)
        try runGit(["commit", "-q", "-m", "tests"], in: repo)
        try runGit(["checkout", "-q", "-b", "task/x"], in: repo)
        return repo
    }

    /// Delegates a verified task through MCP, waits for the real gate to queue it, and delivers it.
    @MainActor
    private func delegateAndGate(_ repo: URL, _ coordinator: AppCoordinator) async throws -> TaskRecord {
        let inbox = InboxStore(workspaceRoot: repo.path)
        let delegator = MCPServer(workspaceRoot: repo.path, environment: ["LINKC_AGENT": "claude"],
                                   ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:], modelLists: TestModelLists.none)
        let base = try runGit(["rev-parse", "HEAD"], in: repo)
        let delegated = try mcpCall(delegator, "linkc_delegate_task", [
            "to": "codex", "prompt": "Make check.sh pass", "tier": "deep",
            "verify": ["branch": "task/x", "base_sha": base, "command": "./check.sh", "test_paths": ["check.sh"], "timeout_seconds": 60]
        ])
        XCTAssertFalse(delegated.isError, delegated.text)
        let task = try XCTUnwrap(inbox.load().tasks.first)
        XCTAssertEqual(task.state, .gating)

        coordinator.processPendingMessages(workspacePath: repo.path)
        let gated = try await waitUntil({ (try? inbox.task(id: task.id))?.state == .queued }, iterations: 500)
        XCTAssertTrue(gated, "gate: \(String(describing: try? inbox.task(id: task.id)?.gate))")
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        return task
    }

    /// The worker: commit one file, then report that commit's sha through MCP.
    private func commitAndReport(_ repo: URL, _ task: TaskRecord, file: String, contents: String) throws -> String {
        try contents.write(to: repo.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try runGit(["add", file], in: repo)
        try runGit(["commit", "-q", "-m", "worker"], in: repo)
        let sha = try runGit(["rev-parse", "HEAD"], in: repo)
        let worker = MCPServer(workspaceRoot: repo.path, environment: ["LINKC_AGENT": "codex"],
                                ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:], modelLists: TestModelLists.none)
        let reported = try mcpCall(worker, "linkc_complete_task", ["task_id": task.id, "status": "done", "summary": "worker change", "sha": sha])
        XCTAssertFalse(reported.isError, reported.text)
        return sha
    }

    @MainActor
    func testVerifiedTaskEndToEnd() async throws {
        let repo = try makeCheckRepo()
        let inbox = InboxStore(workspaceRoot: repo.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try await delegateAndGate(repo, coordinator)

        let sha = try commitAndReport(repo, task, file: "marker.txt", contents: "ok\n")
        coordinator.processPendingMessages(workspacePath: repo.path)

        let done = try await waitUntil({ (try? inbox.task(id: task.id))?.state == .done }, iterations: 500)
        XCTAssertTrue(done, "verdict: \(String(describing: try? inbox.task(id: task.id)?.verdict))")
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] done — verified at \(sha.prefix(7))\n<report from=\"codex\">\nworker change\n</report>"])
    }

    @MainActor
    func testVerifiedTaskFailsWhenTheWorkerEditsTheTests() async throws {
        let repo = try makeCheckRepo()
        let inbox = InboxStore(workspaceRoot: repo.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try await delegateAndGate(repo, coordinator)

        _ = try commitAndReport(repo, task, file: "check.sh", contents: "#!/bin/sh\nexit 0\n")
        coordinator.processPendingMessages(workspacePath: repo.path)

        let failed = try await waitUntil({ (try? inbox.task(id: task.id))?.state == .failed }, iterations: 500)
        XCTAssertTrue(failed, "verdict: \(String(describing: try? inbox.task(id: task.id)?.verdict))")
        XCTAssertEqual(try lines(inbox, task), ["[linkC task \(task.shortId)] failed — test files modified: check.sh\n<report from=\"codex\">\nworker change\n</report>"])
    }

    /// A tiered task only ever reaches a session pinned to that tier.
    @MainActor
    func testATieredTaskOnlyReachesASessionOfThatTier() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(models: .seeded)
        defer { coordinator.shutdown() }

        // claude, not codex: codex only has its deep tier configured in the seed, so it cannot
        // exercise two distinct tiers of the same agent kind.
        let deep = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .deep)
        coordinator.store.updateState(id: deep.id, to: .ready)
        let task = try inbox.createTask(from: .codex, to: .claude, tier: .light, prompt: "Rename a file", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued, "A deep session must not take a light task")

        let light = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light)
        coordinator.store.updateState(id: light.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: light.id)
        coordinator.processPendingMessages(workspacePath: ws)

        let delivered = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(delivered.state, .delivered)
        XCTAssertEqual(delivered.assigneeSessionId, light.id)
    }

    /// An unpinned session is not a candidate for tiered work — it is running a model nobody asked for.
    @MainActor
    func testAnUnpinnedSessionNeverTakesATieredTask() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let unpinned = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new)
        coordinator.store.updateState(id: unpinned.id, to: .ready)
        let task = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "Rename a file", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
    }

    /// A row written before tiers keeps the old routing rather than stalling forever.
    @MainActor
    func testALegacyTaskWithNoTierStillReachesAnIdleSession() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let any = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new)
        coordinator.store.updateState(id: any.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: any.id)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Legacy brief", files: [])
        XCTAssertNil(task.tier, "createTask without a tier records none")

        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.task(id: task.id)?.assigneeSessionId, any.id)
    }

    @MainActor
    func testARerouteKeepsTheTaskTier() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(models: .seeded)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, tier: .light, prompt: "Build a streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.tier, .light, "A rerouted task keeps its tier and resolves it through the new agent's mapping")
    }

    /// A reroute copy keeps the task's effort along with its tier.
    @MainActor
    func testARerouteKeepsTheTaskEffort() async throws {
        let copy = try await rerouteCopy(ofLightTaskAt: .xhigh, models: .seeded)
        XCTAssertNotEqual(copy.toAgent, .claude)
        XCTAssertEqual(copy.effort, .xhigh)
    }

    /// Grok takes no effort from linkC (its effort is in its model ids), so a copy for it carries none
    /// rather than one it cannot run at.
    @MainActor
    func testARerouteToAnAgentThatCannotTakeTheEffortCarriesNone() async throws {
        let models = AgentModelSettings(
            models: [AgentKind.claude.rawValue: ["light": "haiku"],
                     AgentKind.grok.rawValue: ["light": "grok-4.7-low"]],
            defaultTiers: [:])
        let copy = try await rerouteCopy(ofLightTaskAt: .xhigh, models: models)
        XCTAssertEqual(copy.toAgent, .grok)
        XCTAssertNil(copy.effort)
    }

    /// A Claude worker holding a light task at `effort` hits its limit; the copy the reroute made.
    @MainActor
    private func rerouteCopy(ofLightTaskAt effort: ReasoningEffort, models: AgentModelSettings) async throws -> TaskRecord {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light, effort: effort)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, tier: .light, effort: effort,
                                        prompt: "Build a streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))
        return try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
    }

    /// No peer can serve the task's tier (cursor never can, and every other agent has no
    /// model configured for it): the reroute must not cancel the original task, must not create
    /// an undeliverable hop copy, and must not announce a reroute — none of that actually
    /// happened. The session, though, must be marked: leaving it exactly as it was let the very
    /// next tick re-detect the same banner still sitting in the scrollback and re-arm the
    /// agent's cooldown every second, forever (see `testACooldownIsNotReArmedOnEveryTick`).
    @MainActor
    func testATieredTaskWithNoCapablePeerIsLeftAloneOnReroute() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("", for: .codex, tier: .light)
        models.setModel("", for: .agy, tier: .light)
        models.setModel("", for: .grok, tier: .light)
        models.setModel("", for: .opencode, tier: .light)
        models.setModel("", for: .kilo, tier: .light)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, tier: .light, prompt: "Build a streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .started, "no peer can serve the tier — the original task must not be cancelled")
        XCTAssertFalse(try inbox.openTasks().contains { $0.hop == 1 }, "no undeliverable hop copy must ever be created")
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .error,
                       "marked so the next tick's top guard blocks re-entry instead of re-detecting the same limit")
        XCTAssertFalse(try inbox.load().messages.contains { $0.kind == .notice }, "no reroute is announced to the delegator")
    }

    /// The `.error` mark from a no-capable-peer limit must not require a person to click the
    /// tab: once the recorded cooldown for this agent has actually ended, `sampleAgentStates`
    /// clears it on its own, and a task queued in the meantime reaches the session without
    /// anyone ever calling `focusSession`.
    @MainActor
    func testASessionClearsErrorOnceItsCooldownEndsWithoutAFocusClick() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("", for: .codex, tier: .light)
        models.setModel("", for: .agy, tier: .light)
        models.setModel("", for: .grok, tier: .light)
        models.setModel("", for: .opencode, tier: .light)
        models.setModel("", for: .kilo, tier: .light)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let stuck = try inbox.createTask(from: .cursor, to: .claude, tier: .light, prompt: "Build a streaming proxy", files: [])
        try inbox.markTaskDelivered(taskId: stuck.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: stuck.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .error, "no capable peer — marked so this tick does not re-detect it")

        // The recorded cooldown has already ended.
        var seeded = try inbox.load()
        let idx = try XCTUnwrap(seeded.agentLimits.firstIndex { $0.agent == .claude })
        let live = seeded.agentLimits[idx]
        seeded.agentLimits[idx] = AgentLimitStatus(agent: live.agent, reason: live.reason, limitedAt: live.limitedAt,
                                                    cooldownExpiresAt: Date().addingTimeInterval(-1))
        try inbox.saveRaw(seeded)

        // The stuck task is settled, so the session is free again (a worker holding an unreported task
        // gets no other), and a second task is queued for the same agent+tier while it sits `.error`.
        try inbox.cancelTask(taskId: stuck.id, reason: "settled by hand")
        let queued = try inbox.createTask(from: .cursor, to: .claude, tier: .light, prompt: "Second task", files: [])

        coordinator.sampleAgentStates()

        XCTAssertNotEqual(coordinator.store.session(id: session.id)?.state, .error,
                           "the session must recover on its own once its cooldown has ended")
        let delivered = try await waitUntil { (try? inbox.task(id: queued.id))?.state == .delivered }
        XCTAssertTrue(delivered, "a queued task must reach the recovered session without anyone calling focusSession")
    }

    /// A limit with no capable peer must not re-arm its own cooldown every tick. Two mechanisms
    /// guard against it: the branch above now marks the session so a second tick's top-of-function
    /// guard skips re-detection outright, and — belt and suspenders, since a second *session* of
    /// the same agent kind would not be caught by that guard — `recordLimit` itself refuses to
    /// push a still-live cooldown's expiry out. This proves both, seeding a fixed near expiry
    /// (~60s out, far from where an unconditional overwrite would land — roughly now + 900s, the
    /// default cooldown) rather than sleeping to watch the clock move; no whole-second rounding
    /// of the stored ISO8601 timestamp can hide an 840s jump.
    @MainActor
    func testACooldownIsNotReArmedOnEveryTick() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("", for: .codex, tier: .standard)
        models.setModel("", for: .agy, tier: .standard)
        models.setModel("", for: .cursor, tier: .standard)
        models.setModel("", for: .grok, tier: .standard)
        models.setModel("", for: .opencode, tier: .standard)
        models.setModel("", for: .kilo, tier: .standard)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .standard)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, tier: .standard, prompt: "work", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)

        // A cooldown for claude is already live — recordLimit must keep its expiry, not push it
        // out, when the relay re-records the same unhandled limit.
        var seededInbox = try inbox.load()
        let seededExpiry = Date().addingTimeInterval(60)
        seededInbox.agentLimits.append(AgentLimitStatus(
            agent: .claude,
            reason: "usage cap hit or reached",
            limitedAt: Date(),
            cooldownExpiresAt: seededExpiry
        ))
        try inbox.saveRaw(seededInbox)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Usage cap hit.\n")
        _ = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Usage cap hit") ?? false
        }

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))
        let afterFirstTick = try XCTUnwrap(try inbox.isAgentLimited(agent: .claude)?.cooldownExpiresAt)
        XCTAssertEqual(
            afterFirstTick.timeIntervalSince1970, seededExpiry.timeIntervalSince1970, accuracy: 1.0,
            "a live cooldown must keep its expiry, not be pushed out by the same unhandled limit"
        )
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .error, "marked so the next tick cannot re-detect this")

        // A second tick — the same session, still holding the same banner in its scrollback —
        // must not even re-process it, let alone re-arm the cooldown.
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: session.id), "an already-marked session must not be reprocessed")
        let afterSecondTick = try XCTUnwrap(try inbox.isAgentLimited(agent: .claude)?.cooldownExpiresAt)
        XCTAssertEqual(
            afterSecondTick.timeIntervalSince1970, seededExpiry.timeIntervalSince1970, accuracy: 1.0,
            "still unchanged after a second tick"
        )
    }

    /// Bug: a stale banner must not re-arm a limit forever. Codex's own "usage limit" banner can
    /// still sit in the last 50 lines of an idle terminal long after its real window reset. Once
    /// the cooldown clears and `sampleAgentStates` returns the session to `.ready`, the very same
    /// banner is still there — recording a fresh limit from it would lock the agent out again
    /// immediately, forever. Only output that actually changed (the agent printed something new)
    /// may count as a new limit.
    @MainActor
    func testAStaleLimitBannerIsIgnoredOnceItsCooldownEndsButNewOutputCountsAgain() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .working)

        coordinator.terminals.sendInput(sessionId: session.id, text: "You've reached your usage limit.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 50).contains("usage limit") ?? false
        }
        XCTAssertTrue(outputReady)

        // A session whose output holds a limit banner records a limit once.
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))

        // Force the cooldown to have already ended and let the session recover the way
        // `sampleAgentStates` does on its own — same technique as
        // `testASessionClearsErrorOnceItsCooldownEndsWithoutAFocusClick`.
        var seeded = try inbox.load()
        let idx = try XCTUnwrap(seeded.agentLimits.firstIndex { $0.agent == .claude })
        let live = seeded.agentLimits[idx]
        seeded.agentLimits[idx] = AgentLimitStatus(
            agent: live.agent, reason: live.reason, limitedAt: live.limitedAt,
            cooldownExpiresAt: Date().addingTimeInterval(-1)
        )
        try inbox.saveRaw(seeded)
        coordinator.sampleAgentStates()
        XCTAssertNotEqual(coordinator.store.session(id: session.id)?.state, .error, "the session recovers once its cooldown ends")

        // After that limit expires, with the output unchanged, no new limit is recorded: the
        // exact same banner is still the last thing this session ever printed.
        XCTAssertFalse(coordinator.checkLimitsAndReroute(for: session.id), "a stale banner must not re-arm a limit")
        XCTAssertNil(try inbox.isAgentLimited(agent: .claude), "no fresh limit may come from output that has not changed")

        // When new output with a banner appears, it counts again.
        coordinator.terminals.sendInput(sessionId: session.id, text: "You've reached your usage limit again.\n")
        let newOutputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 50).contains("usage limit again") ?? false
        }
        XCTAssertTrue(newOutputReady)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id), "new output with a banner counts as a fresh limit")
        XCTAssertNotNil(try inbox.isAgentLimited(agent: .claude))
    }

    /// codex has no `light` model configured here and cursor never can be pinned — only agy is
    /// a real candidate. `supportedPeers` still lists codex before agy, so a fix that just picks
    /// the first installed, unlimited peer (ignoring tier capability) would wrongly choose codex;
    /// the reroute must pick agy instead.
    @MainActor
    func testARerouteChoosesAPeerThatCanServeTheTier() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("", for: .codex, tier: .light)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new, tier: .light)
        coordinator.store.updateState(id: session.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .cursor, to: .claude, tier: .light, prompt: "Rename a file", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)

        coordinator.terminals.sendInput(sessionId: session.id, text: "Rate limit reached. Please try again later.\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: session.id))

        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .agy, "codex has no light model configured and cursor never can — only agy is a candidate")
        XCTAssertEqual(copy.tier, .light)
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .cancelled)
    }

    /// A tier the settings mapping cannot resolve must never spawn an unpinned session — that
    /// session could never satisfy the tiered task, so the next tick would spawn another one. It
    /// fails the task at once, and tells the delegator what to set, rather than leave it queued
    /// until the queue expires it without a word.
    @MainActor
    func testATieredTaskWithNoConfiguredModelFailsAtOnceRatherThanSpawning() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var models = AgentModelSettings.seeded
        models.setModel("", for: .codex, tier: .light)
        let coordinator = makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let task = try inbox.createTask(from: .claude, to: .codex, tier: .light, prompt: "Rename a file", files: [])

        coordinator.processPendingMessages(workspacePath: ws)
        coordinator.processPendingMessages(workspacePath: ws)

        let failed = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.cancelReason, "Codex's Light tier has no model. Set one in Settings > Models.")
        let told = try inbox.load().messages.filter { $0.taskId == task.id && $0.toAgent == .claude }
        XCTAssertTrue(told.contains { $0.prompt.contains("Codex's Light tier has no model. Set one in Settings > Models.") },
                      told.map(\.prompt).joined(separator: "\n"))
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "an unresolvable tier must never spawn a session, not even once")
    }

    /// A hand-switched session re-derives its tier, and an unmapped model clears the pin so the
    /// relay stops sending it tiered work.
    @MainActor
    func testAModelSwitchCommandRederivesTheSessionTier() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator(models: .seeded)
        defer { coordinator.shutdown() }

        // agy, not codex: codex only has its deep tier configured in the seed, so switching it
        // to another of its own tiers can never be exercised.
        let session = try coordinator.newSession(cwd: ws, agent: .agy, mode: .new, tier: .deep)
        coordinator.store.updateState(id: session.id, to: .ready)

        _ = try inbox.enqueue(from: .agy, to: .agy, kind: .command, body: "/model gemini-4-hydrogen-low")
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(coordinator.store.session(id: session.id)?.modelTier, .light)

        _ = try inbox.enqueue(from: .agy, to: .agy, kind: .command, body: "/model something-nobody-configured")
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNil(coordinator.store.session(id: session.id)?.modelTier, "An unmapped model leaves no pin to trust")
    }

    /// A mark that throws — lock contention, a read-only workspace, anything under
    /// `saveUnlocked` — must never let the text reach the terminal, and the row must stay
    /// `.queued` so the next tick can retry instead of silently losing or doubling it.
    @MainActor
    func testAFailedMarkNeverInjectsTheMessage() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new)
        coordinator.store.updateState(id: session.id, to: .ready)
        // A note is several lines: until the session takes paste it is held before the mark is ever tried.
        try await waitForPasteReady(coordinator, sessionId: session.id)
        let msg = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "should never land")

        // `saveUnlocked` writes a temp file inside `.linkc` and renames it into place; a
        // read-only `.linkc` makes that write fail while the lock file (already created by
        // `enqueue` above) still opens fine and `loadUnlocked`'s plain file read still succeeds —
        // so the read half of the tick works and only the mark's write half throws.
        let fm = FileManager.default
        let linkcPath = (ws as NSString).appendingPathComponent(".linkc")
        let originalPerms = (try fm.attributesOfItem(atPath: linkcPath)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        defer { try? fm.setAttributes([.posixPermissions: originalPerms], ofItemAtPath: linkcPath) }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: linkcPath)

        // Confirm both halves before relying on them.
        let stillPending = try inbox.fetchPending()
        XCTAssertEqual(stillPending.map(\.id), [msg.id], "a read-only .linkc must not break the read")
        XCTAssertThrowsError(try inbox.markMessageDelivered(id: msg.id), "a read-only .linkc must make the mark throw")

        coordinator.processPendingMessages(workspacePath: ws)

        try fm.setAttributes([.posixPermissions: originalPerms], ofItemAtPath: linkcPath)

        XCTAssertEqual(try inbox.load().messages.first { $0.id == msg.id }?.status, .queued,
                       "a failed mark must leave the row queued for the next tick")
        // The mock agent's echo is asynchronous (pty write → `cat` → SwiftTerm parse), so absence
        // must be confirmed by polling rather than reading the buffer once: an injection that
        // hasn't landed yet would otherwise look indistinguishable from one that never happens.
        // Proving an absence means this predicate is always false, so every run pays the full
        // budget — a purpose-tuned 400ms here instead of the default 2s `waitUntil` budget other
        // callers use to wait for something that (usually) actually happens.
        let injected = try await waitUntil({
            coordinator.terminals.session(id: session.id)?.recentOutput(lines: 40).contains("should never land") ?? false
        }, iterations: 20)
        XCTAssertFalse(injected, "a failed mark must never inject the message")
    }

    /// The per-group loop `break`s (not `continue`s) on a non-timeout mark failure, so a message
    /// after the failing one stays queued and untouched rather than jumping ahead of it out of
    /// order. `testAFailedMarkNeverInjectsTheMessage` above enqueues only one message, so `break`
    /// and `continue` are behaviorally identical there and the distinction goes untested — this
    /// needs a THIRD message behind the failing one: only then does `continue` visibly differ (it
    /// would mark and inject that third message, skipping the still-queued second one) from the
    /// correct `break` (the third message is never even attempted). The injected failure targets
    /// only the second message's id, isolating it from the others without a whole-file `flock`.
    @MainActor
    func testAFailedMarkOnAMiddleMessageNeverLetsALaterOneSkipAheadOfIt() async throws {
        let ws = tempDir.path
        let seed = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new)
        coordinator.store.updateState(id: session.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: session.id)
        let first = try seed.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "first should land")
        let second = try seed.enqueue(from: .cursor, to: .codex, kind: .peerNote, body: "second should never land")
        let third = try seed.enqueue(from: .agy, to: .codex, kind: .peerNote, body: "third must not skip ahead")

        let injected = InboxStore(workspaceRoot: ws, failureInjector: { id in
            id == second.id ? LinkCError.server("injected failure for the second message") : nil
        })

        coordinator.dispatchMessages(workspacePath: ws, inboxStore: injected)

        let loaded = try seed.load().messages
        XCTAssertEqual(loaded.first { $0.id == first.id }?.status, .delivered, "the message ahead of the failure must still be marked")
        XCTAssertEqual(loaded.first { $0.id == second.id }?.status, .queued, "the failing mark itself must stay queued")
        XCTAssertEqual(loaded.first { $0.id == third.id }?.status, .queued,
                       "a message behind a failed mark must not skip ahead of it and deliver out of order")

        let output = coordinator.terminals.session(id: session.id)?.recentOutput(lines: 40) ?? ""
        XCTAssertFalse(output.contains("third must not skip ahead"),
                       "the third message must never be injected ahead of the still-queued second one")
    }

    /// `isRelayLockTimeout` used to string-match "Timed out acquiring inbox lock" inside any
    /// `.server` error's message; it now keys on the typed `.lockTimeout` case instead, so a
    /// `.server` error that merely happens to repeat that wording is no longer mistaken for a
    /// real lock timeout, and a real one is recognized regardless of its message text.
    @MainActor
    func testIsRelayLockTimeoutKeysOnTheTypedErrorNotItsMessageText() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        XCTAssertTrue(coordinator.isRelayLockTimeout(LinkCError.lockTimeout("anything at all")))
        XCTAssertFalse(coordinator.isRelayLockTimeout(
            LinkCError.server("Timed out acquiring inbox lock after 0.5s at /tmp/.linkc/.inbox.lock")
        ))
    }

    /// A contended lock on the delegator lookup (`inboxStore.task(id:)`, resolving which session
    /// delegated the task a notice is about) must end the tick — falling through would hand the
    /// notice to a different session of the same kind, a real misroute, not merely a late one.
    /// The existing coverage of this call's error handling flocks the WHOLE inbox file, so
    /// `expireTasks` (the first phase) already times out and the delegator lookup is never
    /// reached; the injectable failure hook isolates this one call instead.
    @MainActor
    func testDispatchMessagesEndsTheTickRatherThanMisroutingWhenTheDelegatorLookupHitsALockTimeout() throws {
        let ws = tempDir.path
        let seed = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        // If the lock-timeout branch didn't stop the tick right there, this is the session a
        // misrouted notice would fall through to — any other `.claude` session in the workspace.
        let fallback = try coordinator.newSession(cwd: ws, agent: .claude, mode: .new)
        coordinator.store.updateState(id: fallback.id, to: .ready)

        let task = try seed.createTask(from: .claude, to: .codex, prompt: "brief", files: [])
        let notice = try seed.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "done")

        let injected = InboxStore(workspaceRoot: ws, failureInjector: { id in
            id == task.id ? LinkCError.lockTimeout("Timed out acquiring inbox lock after 0.5s at \(ws)/.linkc/.inbox.lock") : nil
        })

        let stopped = coordinator.dispatchMessages(workspacePath: ws, inboxStore: injected)

        XCTAssertTrue(stopped, "a lock-timeout on the delegator lookup must end the tick rather than fall through")
        XCTAssertEqual(try seed.load().messages.first { $0.id == notice.id }?.status, .queued,
                       "the notice must stay queued for the next tick, not be routed to a fallback session")
    }

    /// Mark-before-inject means the mark's own disk I/O and lock wait sit inside the window
    /// between reading the target session and calling `sendInput` — a child that dies in that
    /// window would otherwise get its message marked `.delivered` and then silently dropped by
    /// `sendInput`'s liveness guard, with no trace anywhere. The liveness check right before the
    /// mark must catch a session whose child has already exited and leave the row `.queued`.
    @MainActor
    func testDispatchMessagesLeavesTheMessageQueuedWhenTheTargetsChildHasAlreadyExited() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: ws, agent: .codex, mode: .new)
        coordinator.store.updateState(id: session.id, to: .ready)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: session.id))

        // Neutralize the real onTerminated → cleanup wiring: in production, a dead child is
        // pruned from both the store and terminals as soon as the exit is observed, which would
        // make `target` nil in `dispatchMessages` and exercise a different path (spawn a fresh
        // session) than the one this test covers. Killing the child directly, without letting
        // cleanup run, reproduces the actual race this fix targets: a session that is still
        // `.ready` and present in the store, but whose process has already exited.
        terminal.onTerminated = nil

        let msg = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "should never land")

        terminal.terminate()
        let exited = try await waitUntil { !terminal.isRunning }
        XCTAssertTrue(exited, "mock agent child never exited")

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.load().messages.first { $0.id == msg.id }?.status, .queued,
                       "a target whose child already exited must never be marked delivered")
        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .ready,
                       "only the message is skipped; this check does not touch the session record")
    }

    /// The relay must not hold the main actor waiting on a contended lock. With the inbox lock
    /// held by another holder, a tick has to give up quickly rather than stalling the UI.
    @MainActor
    func testATickDoesNotBlockTheMainActorOnAContendedLock() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        _ = try inbox.createTask(from: .claude, to: .codex, tier: .standard, prompt: "brief", files: [])
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let lockPath = tempDir.appendingPathComponent(".linkc/.inbox.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        XCTAssertGreaterThan(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer { flock(fd, LOCK_UN); close(fd) }

        let start = Date()
        coordinator.processPendingMessages(workspacePath: ws)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.5, "a contended tick must yield quickly, not wait out a 5s timeout per call")
    }

    /// A session the relay spawns to carry a task is a worker.
    @MainActor
    func testTheRelaysSpawnIsAWorker() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "spawn a worker", files: [])

        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)

        let spawned = try XCTUnwrap(coordinator.store.sessions.first { $0.agentKind == .codex })
        XCTAssertTrue(spawned.isWorker)
    }

    // MARK: - Managers

    /// The relay starts a manager for a manager's task and binds the role to that session, with who started it.
    /// It is delivered there and nowhere else, however many idle sessions could carry the task.
    @MainActor
    func testAManagersTaskStartsASessionThatIsItsManager() async throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let lead = try coordinator.newSession(cwd: ws, agent: .claude)
        let idle = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: idle.id, to: .ready)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: lead.id, prompt: "Lead it", files: [], role: .manager)

        coordinator.dispatchTasks(workspacePath: ws, inboxStore: inbox)

        let manager = try XCTUnwrap(coordinator.store.sessions.first { $0.id != lead.id && $0.id != idle.id })
        XCTAssertEqual(manager.origin, SessionOrigin(role: .manager, taskId: task.id, parentSessionId: lead.id, homeProject: nil))
        XCTAssertEqual(coordinator.role(of: manager), .manager)
        XCTAssertEqual(coordinator.manifest.entries.first { $0.linkcId == manager.id }?.origin, manager.origin, "kept across a relaunch")

        coordinator.store.updateState(id: manager.id, to: .ready)
        let delivered = try await waitUntil {
            coordinator.processPendingMessages(workspacePath: ws)
            return (try? inbox.task(id: task.id))?.assigneeSessionId == manager.id
        }
        XCTAssertTrue(delivered, "the task goes to the session started for it")
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: manager.id).contains { $0.contains("You are the manager of this work") })
    }

    /// A worker is reused, so its parent is whoever gave it the task it holds now.
    @MainActor
    func testAReusedWorkersParentIsTheSessionThatGaveItItsTask() async throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let first = SessionOrigin(role: .worker, taskId: "earlier", parentSessionId: "manager-1", homeProject: nil)
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true, origin: first)
        coordinator.store.updateState(id: worker.id, to: .ready)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "manager-2", prompt: "Do it", files: [])

        let delivered = try await waitUntil {
            coordinator.processPendingMessages(workspacePath: ws)
            return (try? inbox.task(id: task.id))?.assigneeSessionId == worker.id
        }

        XCTAssertTrue(delivered)
        let bound = SessionOrigin(role: .worker, taskId: task.id, parentSessionId: "manager-2", homeProject: nil)
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.origin, bound)
        XCTAssertEqual(coordinator.manifest.entries.first { $0.linkcId == worker.id }?.origin, bound)
    }

    /// A manager that ends its turn to wait for its workers has not stopped short: nothing is typed into it and the
    /// orchestrator hears nothing. Once nothing is out and it still sits idle without a report, the usual line goes.
    @MainActor
    func testATurnThatEndsToWaitForWorkersIsNotASilentOne() throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let elsewhere = tempDir.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer { coordinator.shutdown() }
        let manager = try coordinator.newSession(cwd: ws, agent: .codex)
        let lead = try inbox.createTask(from: .claude, to: .codex, prompt: "Lead it", files: [], role: .manager)
        try inbox.markTaskDelivered(taskId: lead.id, sessionId: manager.id)
        try inbox.markTaskStarted(taskId: lead.id)
        let part = try inbox.createTask(from: .codex, to: .agy, fromSessionId: manager.id, prompt: "Part a", files: [], hop: 1)
        try inbox.recordSent(SentTask(taskId: "far", project: ProjectPath.canonical(elsewhere.path), fromSessionId: manager.id,
                                      fromAgent: .codex, toAgent: .agy, open: true))
        coordinator.store.updateState(id: manager.id, to: .finished)

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: manager.id, workspacePath: ws), 0, "a worker is out")
        try inbox.cancelTask(taskId: part.id, reason: "done with it")
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: manager.id, workspacePath: ws), 0, "one is out in a worktree")
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: manager.id).isEmpty)

        // Another turn state in between, such as a question from a subagent, does not make linkC forget it.
        coordinator.store.updateState(id: manager.id, to: .waitingPermission)
        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        coordinator.store.updateState(id: manager.id, to: .finished)

        XCTAssertEqual(try inbox.markSentLost(taskId: "far", body: "its folder is gone"), .told)
        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: manager.id).isEmpty, "the last report may be on its way to it")
        clock.set(clock.now().addingTimeInterval(AppCoordinator.waitedTurnEndGrace + 1))
        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: manager.id).filter { $0.contains("still open") }.count, 1)
        XCTAssertNil(try inbox.load().messages.first { $0.kind == .completion && $0.taskId == lead.id }, "the orchestrator hears nothing")
    }

    /// linkC quit while a manager waited for its own subagents, which ended with it. No turn end will come, so it is
    /// asked for its report once it has sat idle.
    @MainActor
    func testASessionRelaunchedWithItsTaskOpenIsAskedForItsReport() throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "lead", prompt: "Lead it", files: [], role: .manager)
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "m")
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.manifest.upsert(RestorableSession(
            linkcId: "m", cwd: ws, title: "Lead it", agentKind: .codex, wasActiveOnQuit: true, isWorker: true,
            origin: SessionOrigin(role: .manager, taskId: task.id, parentSessionId: "lead", homeProject: nil)))
        coordinator.restoreActiveSessions()
        XCTAssertEqual(coordinator.store.session(id: "m")?.isManager, true)

        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        coordinator.store.updateState(id: "m", to: .ready)
        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: "m").isEmpty)
        clock.set(clock.now().addingTimeInterval(AppCoordinator.waitedTurnEndGrace + 1))
        coordinator.settleWaitedTurnEnds(workspacePath: ws, inboxStore: inbox)
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: "m").filter { $0.contains("still open") }.count, 1)
    }

    /// The same for the subagents it started itself, which only its own files tell of.
    @MainActor
    func testATurnThatEndsWithSubagentsRunningIsNotASilentOne() throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer { coordinator.shutdown() }
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        let manager = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Lead it", files: [], role: .manager)
        try inbox.markTaskDelivered(taskId: task.id, sessionId: manager.id)
        try inbox.markTaskStarted(taskId: task.id)
        let transcript = try workerTranscript(spawnedAt: clock.now(), subagentWrittenAt: clock.now())
        tracker.bind(sessionId: manager.id, transcriptPath: transcript.path)
        tracker.refreshSession(manager.id)
        XCTAssertEqual(tracker.runningSubagents(manager.id, now: clock.now()), 1)
        coordinator.store.updateState(id: manager.id, to: .finished)

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: manager.id, workspacePath: ws), 0)
        XCTAssertTrue(coordinator.recentlyInjectedTexts(sessionId: manager.id).isEmpty)

        tracker.sweepAgents(manager.id, at: clock.now())
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: manager.id, workspacePath: ws), 1, "none runs now: the usual line")
    }

    /// An idle worker is closed once past the grace; the user's session never is.
    @MainActor
    func testAnIdleWorkerIsClosedAfterTheGraceAndTheUsersSessionIsNot() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.store.updateState(id: mine.id, to: .finished)

        clock.set(Date().addingTimeInterval(9 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "9 minutes idle: still inside the grace")

        clock.set(Date().addingTimeInterval(11 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "past the grace with no task: closed")
        XCTAssertNotNil(coordinator.store.session(id: mine.id), "the user's session is never closed")
    }

    // MARK: - A worker's subagents hold it at work only while they show signs of life

    /// A worker whose transcript spawns one subagent, `toolu_W`, at `spawnedAt`; with `writtenAt`, the
    /// subagent has its own transcript, last written then.
    private func workerTranscript(spawnedAt: Date, subagentWrittenAt writtenAt: Date? = nil) throws -> URL {
        let transcript = tempDir.appendingPathComponent("worker-transcript.jsonl")
        try """
        {"type":"assistant","timestamp":"\(spawnedAt.formatted(.iso8601))","message":{"content":[{"type":"tool_use","id":"toolu_W","name":"Agent","input":{"description":"Map the code","subagent_type":"Explore"}}]}}

        """.write(to: transcript, atomically: true, encoding: .utf8)
        if let writtenAt {
            let folder = tempDir.appendingPathComponent("worker-transcript/subagents")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #"{"agentType":"Explore","toolUseId":"toolu_W"}"#
                .write(to: folder.appendingPathComponent("agent-w.meta.json"), atomically: true, encoding: .utf8)
            try "\n".write(to: folder.appendingPathComponent("agent-w.jsonl"), atomically: true, encoding: .utf8)
            try subagentWrote(at: writtenAt)
        }
        return transcript
    }

    /// The subagent's own transcript grows: its last write is at `date`.
    private func subagentWrote(at date: Date) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: date],
            ofItemAtPath: tempDir.appendingPathComponent("worker-transcript/subagents/agent-w.jsonl").path)
    }

    /// A clock on a whole second, so the spawn timestamps (whole seconds) and the clock agree.
    private func wholeSecondClock() -> ControllableClock {
        ControllableClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
    }

    /// A worker whose own turn ended while a subagent still runs is not idle: the reaper keeps it past
    /// the grace, and once the count is back to zero it gets the full grace again from that moment.
    @MainActor
    func testAWorkerWhoseSubagentsStillRunIsNotReapedUntilTheyEnd() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let transcript = try workerTranscript(spawnedAt: start, subagentWrittenAt: start)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .finished)
        tracker.bind(sessionId: worker.id, transcriptPath: transcript.path)
        tracker.refreshSession(worker.id)
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: start), 1)

        // Its subagent was still writing a minute ago.
        clock.set(start.addingTimeInterval(11 * 60))
        try subagentWrote(at: clock.now().addingTimeInterval(-60))
        tracker.refreshSession(worker.id)
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a subagent still runs: not idle, not closed")

        // The count goes to zero: a worker that has sat idle for 11 minutes starts its grace over from here.
        tracker.sweepAgents(worker.id, at: clock.now())
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: clock.now()), 0)
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "its subagents just ended: the full grace again")

        clock.set(clock.now().addingTimeInterval(9 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "9 minutes after the drop: still inside the grace")

        clock.set(clock.now().addingTimeInterval(61))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the grace has run out from the drop: closed")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
    }

    /// A spawn that never completes (a crashed subagent, or a resumed transcript with an unmatched spawn)
    /// and has no transcript of its own holds the worker for ten minutes after its spawn; then the
    /// worker is reaped on the normal grace counted from that moment, not from when it went idle.
    @MainActor
    func testAWorkerWhoseSubagentNeverCompletesIsReapedOnTheGraceFromWhenItsRunWentStale() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let transcript = try workerTranscript(spawnedAt: start)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .codex)  // on screen, so the worker is not
        coordinator.store.updateState(id: worker.id, to: .finished)
        tracker.bind(sessionId: worker.id, transcriptPath: transcript.path)
        tracker.refreshSession(worker.id)

        clock.set(start.addingTimeInterval(9 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "spawned 9 minutes ago: it still holds the worker")

        clock.set(start.addingTimeInterval(11 * 60))
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: clock.now()), 0, "no completion and no transcript for over ten minutes")
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "the grace counts from the moment it went stale, at 10 minutes")

        clock.set(start.addingTimeInterval(20 * 60 - 1))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a second short of the grace from the moment it went stale")

        clock.set(start.addingTimeInterval(20 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the normal grace has passed since it went stale: closed")
    }

    /// A run whose own transcript keeps growing keeps holding the worker however long ago it spawned;
    /// once the transcript stops growing the run goes stale ten minutes later and the grace starts then.
    @MainActor
    func testAWorkerWhoseSubagentTranscriptKeepsGrowingIsKeptThenReapedOnceItStops() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let transcript = try workerTranscript(spawnedAt: start, subagentWrittenAt: start)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .codex)  // on screen, so the worker is not
        coordinator.store.updateState(id: worker.id, to: .finished)
        tracker.bind(sessionId: worker.id, transcriptPath: transcript.path)
        tracker.refreshSession(worker.id)

        for minutes in [5.0, 12, 18, 25] {
            clock.set(start.addingTimeInterval(minutes * 60))
            try subagentWrote(at: clock.now().addingTimeInterval(-30))
            tracker.refreshSession(worker.id)
            coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
            XCTAssertNotNil(coordinator.store.session(id: worker.id), "still writing at minute \(minutes): kept")
        }

        // Its last write was at minute 24.5; it goes stale at 34.5, and the grace runs to 44.5.
        clock.set(start.addingTimeInterval(34 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "ten minutes not yet passed since its last write")

        clock.set(start.addingTimeInterval(35 * 60))
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: clock.now()), 0)
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "gone stale a moment ago: the grace has just begun")

        clock.set(start.addingTimeInterval(45 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the grace has passed since it went stale: closed")
    }

    /// The delegator's request is decided with the worker's real subagent count: refused while one runs,
    /// and granted once the count is back to zero and the grace has passed.
    @MainActor
    func testTheDelegatorsCloseRequestIsRefusedWhileASubagentRunsThenGranted() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        let (worker, mine, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        let transcript = try workerTranscript(spawnedAt: start, subagentWrittenAt: start)
        tracker.bind(sessionId: worker.id, transcriptPath: transcript.path)
        tracker.refreshSession(worker.id)
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: start), 1)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a worker running a subagent is not closed for the delegator")
        let refusal = try XCTUnwrap(closeRequest(inbox, task).refusal)
        XCTAssertTrue(refusal.contains("not idle"), refusal)
        XCTAssertTrue(refusal.contains("still running 1 subagent"), refusal)

        // The subagent ends, and the delegator asks again once the grace has passed.
        tracker.sweepAgents(worker.id, at: clock.now())
        clock.set(start.addingTimeInterval(11 * 60))
        XCTAssertEqual(tracker.runningSubagents(worker.id, now: clock.now()), 0)
        _ = try inbox.requestClose(taskId: task.id, by: .delegator)
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNil(coordinator.store.session(id: worker.id), "no subagent runs now: closed")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
        let granted = try closeRequest(inbox, task)
        XCTAssertNotNil(granted.closedAt)
        XCTAssertNil(granted.refusal)
    }

    /// A worker can land on screen without ever being adopted — a relaunch, or the fallback that
    /// hands the selection to the newest terminal when the one on screen closes. If the user is
    /// looking at it (typing into it, even), the idle reaper must never close it out from under
    /// them, however long it has sat idle.
    @MainActor
    func testReapIdleWorkersNeverClosesTheWorkerOnScreen() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        XCTAssertEqual(coordinator.terminals.selectedId, worker.id, "the new worker starts on screen")
        coordinator.store.updateState(id: worker.id, to: .finished)

        clock.set(Date().addingTimeInterval(11 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "the worker on screen must not be closed")
    }

    /// A worker can land on screen without being opened (the fallback when the one on screen
    /// closes). If the user types into it, it is theirs: switching away must not leave it to close.
    @MainActor
    func testAWorkerTheUserTypedIntoIsNotClosedWhenTheyLeaveIt() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.terminals.select(worker.id)
        coordinator.terminals.session(id: worker.id)?.terminalView.send(txt: "x")
        coordinator.terminals.select(mine.id)
        coordinator.store.updateState(id: worker.id, to: .finished)

        clock.set(Date().addingTimeInterval(11 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a worker the user typed into is theirs")
    }

    /// Wiring check: the idle-worker phase is reached through the relay tick, not just directly
    /// callable — a previous review deleted that phase from `processPendingMessages` and every
    /// test that called `reapIdleWorkers` directly stayed green. This one goes through the real
    /// entry point.
    @MainActor
    func testProcessPendingMessagesClosesAnIdleWorkerPastTheGrace() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.store.updateState(id: mine.id, to: .finished)

        clock.set(Date().addingTimeInterval(11 * 60))
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNil(coordinator.store.session(id: worker.id), "past the grace with no task: closed through the tick")
        XCTAssertNotNil(coordinator.store.session(id: mine.id), "the user's session is never closed")
    }

    /// A worker still holding an open task is never closed, however long it has been idle.
    @MainActor
    func testAWorkerHoldingATaskIsNotClosed() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "held", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        coordinator.store.updateState(id: worker.id, to: .finished)

        clock.set(Date().addingTimeInterval(60 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id))
    }

    /// A worker whose task has ended is closed a minute later, not ten, and only the worker: the
    /// user's session that carried a task of its own stays.
    @MainActor
    func testAWorkerIsClosedAMinuteAfterItsTaskEnds() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "finish", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        let myTask = try inbox.createTask(from: .claude, to: .codex, prompt: "mine", files: [])
        try inbox.markTaskDelivered(taskId: myTask.id, sessionId: mine.id)
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        try inbox.cancelTask(taskId: myTask.id, reason: "not needed")
        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.store.updateState(id: mine.id, to: .finished)

        clock.set(Date().addingTimeInterval(30))
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "30 s after the task ended: still inside the grace")

        clock.set(Date().addingTimeInterval(61))
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNil(coordinator.store.session(id: worker.id), "a minute after its task ended: closed through the tick")
        XCTAssertNotNil(coordinator.store.session(id: mine.id), "the user's session is never closed")
    }

    /// A follow-up for the same agent kind inside the grace reuses the finished worker: the tick
    /// that would have closed it hands it the task instead, and no second session is launched.
    @MainActor
    func testAFollowUpInsideTheGraceReusesTheWorker() async throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        let first = try inbox.createTask(from: .claude, to: .codex, prompt: "first", files: [])
        try inbox.markTaskDelivered(taskId: first.id, sessionId: worker.id)
        try inbox.cancelTask(taskId: first.id, reason: "done with it")
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)

        clock.set(Date().addingTimeInterval(30))
        let followUp = try inbox.createTask(from: .claude, to: .codex, prompt: "second", files: [])
        clock.set(Date().addingTimeInterval(61))
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "the follow-up must not lose its worker to the close")
        XCTAssertEqual(coordinator.store.sessions.count, 2, "the follow-up must not launch a second worker")
        XCTAssertEqual(try inbox.task(id: followUp.id)?.assigneeSessionId, worker.id)
    }

    @MainActor
    func testTheWorkerOnScreenIsNotClosedWhenItsTaskEnds() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        XCTAssertEqual(coordinator.terminals.selectedId, worker.id, "the new worker starts on screen")
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "finish", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        coordinator.store.updateState(id: worker.id, to: .finished)

        clock.set(Date().addingTimeInterval(120))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "the worker on screen must not be closed")
    }

    /// A worker that handed a task on is still waiting for its report: closing the worker first
    /// sends that report to any session of the delegating kind, possibly the user's.
    @MainActor
    func testAWorkerWaitingOnATaskItDelegatedIsNotClosedWhenItsOwnTaskEnds() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "finish", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        let sub = try inbox.createTask(from: .codex, to: .agy, fromSessionId: worker.id, prompt: "sub-task", files: [])
        try inbox.markTaskDelivered(taskId: sub.id, sessionId: "elsewhere")
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        coordinator.store.updateState(id: worker.id, to: .finished)

        clock.set(Date().addingTimeInterval(11 * 60))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "waiting on a sub-task: kept, even past the idle backstop")

        try inbox.cancelTask(taskId: sub.id, reason: "not needed")
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "once the sub-task ended, the worker goes")
    }

    /// The completion rule needs a whole grace of quiet, not just an old task: a worker that
    /// looked busy a moment ago (a false turn end read off its screen, a peer note still being
    /// worked) is not finished because its task ended long ago.
    @MainActor
    func testAWorkerThatWentIdleJustNowIsNotClosedBecauseItsTaskEndedLongAgo() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "finish", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        var raw = try inbox.load()
        raw.tasks[0].finishedAt = Date().addingTimeInterval(-120)
        try inbox.saveRaw(raw)
        coordinator.store.updateState(id: worker.id, to: .finished)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "idle for an instant: its task ending long ago is not enough")

        clock.set(Date().addingTimeInterval(61))
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNil(coordinator.store.session(id: worker.id), "idle for the whole grace: closed")
    }

    /// linkC types only into a session that reads as idle, and that reading lags what was typed.
    /// A note typed into a finished worker just before its grace ends must not be followed by a
    /// close on the next tick, before the worker's state has moved.
    @MainActor
    func testANoteTypedIntoAFinishedWorkerNearTheEndOfItsGraceIsNotFollowedByAClose() async throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = ControllableClock()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "finish", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        coordinator.store.updateState(id: worker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: worker.id)

        clock.set(Date().addingTimeInterval(59))
        let note = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "one more thing")
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertEqual(try inbox.load().messages.first { $0.id == note.id }?.status, .delivered, "the note reached the worker")

        clock.set(Date().addingTimeInterval(62))
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "typed into after its task ended: not closed on the next tick")
    }

    // MARK: - Close requests

    /// A workspace with a worker (finished, its task reported) and a session of the user's on
    /// screen. The task was delegated by Claude session "D".
    @MainActor
    private func reportedWorker(
        _ coordinator: AppCoordinator, inbox: InboxStore,
        workerState: SessionState = .finished, taskState: TaskState = .reported
    ) throws -> (worker: Session, mine: Session, task: TaskRecord) {
        let ws = inbox.workspaceRoot
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(
            from: .claude, to: .codex, fromSessionId: "D", prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        switch taskState {
        case .reported:
            try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "did it"))
        case .cancelled:
            try inbox.cancelTask(taskId: task.id, reason: "not needed")
        default:
            break
        }
        coordinator.store.updateState(id: worker.id, to: workerState)
        coordinator.store.updateState(id: mine.id, to: .finished)
        return (worker, mine, try XCTUnwrap(inbox.task(id: task.id)))
    }

    /// `reportedWorker`, with a close request from `requester` already waiting on the task.
    @MainActor
    private func workerWithRequest(
        _ coordinator: AppCoordinator, inbox: InboxStore, by requester: CloseRequest.Requester,
        workerState: SessionState = .finished, taskState: TaskState = .reported
    ) throws -> (worker: Session, mine: Session, task: TaskRecord) {
        let scene = try reportedWorker(coordinator, inbox: inbox, workerState: workerState, taskState: taskState)
        _ = try inbox.requestClose(taskId: scene.task.id, by: requester)
        return (scene.worker, scene.mine, try XCTUnwrap(inbox.task(id: scene.task.id)))
    }

    @MainActor
    private func closeRequest(_ inbox: InboxStore, _ task: TaskRecord) throws -> CloseRequest {
        try XCTUnwrap(inbox.task(id: task.id)?.closeRequest)
    }

    @MainActor
    func testADelegatorsRequestClosesAnIdleWorkerAtOnce() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNil(coordinator.store.session(id: worker.id), "an idle worker the delegator asked to close is closed")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
        let request = try closeRequest(inbox, task)
        XCTAssertNotNil(request.closedAt, "the answer must be on the task for the caller to read")
        XCTAssertNil(request.refusal)
    }

    @MainActor
    func testARequestIsReachedThroughTheRelayTick() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNil(coordinator.store.session(id: worker.id))
        XCTAssertNotNil(try closeRequest(inbox, task).closedAt)
    }

    @MainActor
    func testARequestNeverClosesASessionTheUserOpened() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        let other = try coordinator.newSession(cwd: ws, agent: .claude)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: mine.id)
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        coordinator.store.updateState(id: mine.id, to: .finished)
        XCTAssertEqual(coordinator.terminals.selectedId, other.id)
        _ = try inbox.requestClose(taskId: task.id, by: .delegator)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: mine.id), "a session the user opened is never closed")
        let request = try closeRequest(inbox, task)
        XCTAssertTrue(try XCTUnwrap(request.refusal).contains("not a worker linkC launched"))
    }

    @MainActor
    func testARequestNeverClosesAWorkerTheUserHasTakenOver() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        coordinator.terminals.session(id: worker.id)?.terminalView.send(txt: "x")
        coordinator.terminals.select(mine.id)
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, false, "typing into it adopts the worker")

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "an adopted worker is never closed")
        XCTAssertNotNil(try closeRequest(inbox, task).refusal)
    }

    @MainActor
    func testARequestNeverClosesTheSessionOnScreen() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        coordinator.terminals.select(worker.id)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "the worker on screen must not be closed")
        XCTAssertTrue(try XCTUnwrap(closeRequest(inbox, task).refusal).contains("on screen"))
    }

    @MainActor
    func testTheDelegatorsRequestIsRefusedWhileTheWorkerIsBusy() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(
            coordinator, inbox: inbox, by: .delegator, workerState: .working)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a busy worker is not closed")
        XCTAssertTrue(try XCTUnwrap(closeRequest(inbox, task).refusal).contains("not idle"))
    }

    @MainActor
    func testAWorkersOwnRequestWaitsForItsTurnToEndThenCloses() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(
            coordinator, inbox: inbox, by: .worker, workerState: .working)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "still finishing its turn")
        XCTAssertTrue(try closeRequest(inbox, task).isPending, "the request waits rather than being refused")

        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNil(coordinator.store.session(id: worker.id), "closed once its turn ended")
        XCTAssertNotNil(try closeRequest(inbox, task).closedAt)
    }

    @MainActor
    func testARequestIsRefusedForAWorkerLinkCTypedIntoAfterItsTaskEnded() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        // A reported task: a cancelled one is closed whatever was typed in, since the stop notice is typed too.
        let (worker, _, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        clock.set(start.addingTimeInterval(30))
        coordinator.recordInjection(sessionId: worker.id, text: "one more thing")

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "it may be acting on what was typed in")
        XCTAssertTrue(try XCTUnwrap(closeRequest(inbox, task).refusal).contains("typed"))
    }

    @MainActor
    func testARequestIsRefusedOnceTheWorkerHoldsAnotherTask() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(coordinator, inbox: inbox, by: .worker)
        let next = try inbox.createTask(from: .claude, to: .codex, prompt: "next", files: [])
        try inbox.markTaskDelivered(taskId: next.id, sessionId: worker.id)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a worker with new work is kept")
        XCTAssertTrue(try XCTUnwrap(closeRequest(inbox, task).refusal).contains(next.shortId))
    }

    @MainActor
    func testARequestForASessionThatIsAlreadyGoneIsAnsweredClosed() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        coordinator.stopSession(worker.id)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        let request = try closeRequest(inbox, task)
        XCTAssertNotNil(request.closedAt)
        XCTAssertNil(request.refusal)
    }

    @MainActor
    func testARequestClosesOnlyTheWorkerItNames() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, _) = try workerWithRequest(coordinator, inbox: inbox, by: .delegator)
        let bystander = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        coordinator.store.updateState(id: bystander.id, to: .finished)
        coordinator.terminals.select(mine.id)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertNil(coordinator.store.session(id: worker.id))
        XCTAssertNotNil(coordinator.store.session(id: bystander.id), "an idle worker nobody asked about stays inside its grace")
    }

    // MARK: - The close tools against a real coordinator

    /// An MCP server for a caller in `session`, whose wait for linkC's answer runs a relay pass.
    @MainActor
    private func closeServer(
        _ coordinator: AppCoordinator, workspace ws: String, as agent: AgentKind = .claude, session: String = "D"
    ) -> MCPServer {
        MCPServer(
            workspaceRoot: ws, environment: ["LINKC_AGENT": agent.rawValue, "LINKC_SESSION": session],
            ancestorResolver: { _ in nil }, sessionResolver: { nil }, usageReaders: [:],
            closeAnswerWait: MCPServer.CloseAnswerWait(timeout: 1, interval: 0.1, sleep: { _ in
                MainActor.assumeIsolated {
                    _ = coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: InboxStore(workspaceRoot: ws))
                }
            }),
            modelLists: TestModelLists.none)
    }

    @MainActor
    func testTheCloseToolClosesAnIdleWorkerItsDelegatorLaunched() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try reportedWorker(coordinator, inbox: inbox)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertFalse(res.isError, res.text)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the worker is closed")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
    }

    @MainActor
    func testTheCloseToolRefusesASessionTheUserOpened() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "D", prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: mine.id)
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "did it"))
        coordinator.store.updateState(id: mine.id, to: .finished)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertTrue(res.isError, res.text)
        XCTAssertTrue(res.text.contains("not a worker linkC launched"), res.text)
        XCTAssertNotNil(coordinator.store.session(id: mine.id), "a session the user opened stays")
    }

    @MainActor
    func testTheCloseToolRefusesAWorkerTheUserHasTakenOver() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try reportedWorker(coordinator, inbox: inbox)
        coordinator.terminals.session(id: worker.id)?.terminalView.send(txt: "x")   // the user types into it
        coordinator.terminals.select(mine.id)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertTrue(res.isError, res.text)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "an adopted worker stays")
    }

    /// The user's report: a worker they only opened (its tab, a split pane) and then left could no longer
    /// be closed by the agent that delegated to it. Opening is not typing: it stays closable.
    @MainActor
    func testTheCloseToolClosesAWorkerTheUserOnlyOpened() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try reportedWorker(coordinator, inbox: inbox)
        coordinator.focusSession(worker.id)
        coordinator.terminals.select(mine.id)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertFalse(res.isError, res.text)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the worker is closed")
    }

    @MainActor
    func testTheCloseToolRefusesABusyWorker() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try reportedWorker(coordinator, inbox: inbox, workerState: .working)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertTrue(res.isError, res.text)
        XCTAssertTrue(res.text.contains("not idle"), res.text)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "a busy worker stays")
    }

    /// The user's report: an orchestrator cancelled a worker's task, the worker kept working (the stop
    /// notice waits for an idle prompt), and the close was refused as "not idle". Cancelling and then
    /// closing is how an orchestrator replaces a worker, so it must work on a busy one.
    @MainActor
    func testTheCloseToolClosesABusyWorkerOnACancelledTask() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, mine, task) = try reportedWorker(
            coordinator, inbox: inbox, workerState: .working, taskState: .cancelled)

        let res = try mcpCall(closeServer(coordinator, workspace: ws), "linkc_close_worker", ["task_id": task.id])

        XCTAssertFalse(res.isError, res.text)
        XCTAssertNil(coordinator.store.session(id: worker.id), "a cancelled task's worker is closed even while busy")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
    }

    /// The other half of the report: linkC's own stop notice, typed into the worker after the cancel,
    /// made the close read as "linkC typed into it after its task ended".
    @MainActor
    func testTheCloseToolClosesACancelledTasksWorkerAfterLinkCTypedTheStopNotice() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let clock = wholeSecondClock()
        let start = clock.now()
        let coordinator = makeCoordinator(now: clock.now)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try reportedWorker(
            coordinator, inbox: inbox, workerState: .finished, taskState: .delivered)
        let server = closeServer(coordinator, workspace: ws)

        let cancel = try mcpCall(server, "linkc_cancel_task", ["task_id": task.id, "reason": "replaced"])
        XCTAssertFalse(cancel.isError, cancel.text)
        // The relay delivers the queued stop notice once the worker reads as idle.
        clock.set(start.addingTimeInterval(30))
        coordinator.recordInjection(sessionId: worker.id, text: "cancelled: replaced. Stop work on it.")

        let res = try mcpCall(server, "linkc_close_worker", ["task_id": task.id])

        XCTAssertFalse(res.isError, res.text)
        XCTAssertNil(coordinator.store.session(id: worker.id), "the stop notice linkC typed does not keep the worker")
    }

    @MainActor
    func testTheCloseToolRefusesAnotherSessionOfTheDelegatingKind() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let (worker, _, task) = try reportedWorker(coordinator, inbox: inbox)

        let res = try mcpCall(
            closeServer(coordinator, workspace: ws, session: "E"), "linkc_close_worker", ["task_id": task.id])

        XCTAssertTrue(res.isError, res.text)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "another delegator's worker stays")
    }

    /// The worker closes itself: it reports with `close_session` while still finishing its turn, so
    /// the relay waits for the turn to end before closing it.
    @MainActor
    func testAWorkerThatReportsWithCloseSessionIsClosedWhenItsTurnEnds() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: mine.id, to: .finished)
        coordinator.store.updateState(id: worker.id, to: .working)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)

        let res = try mcpCall(closeServer(coordinator, workspace: ws, as: .codex, session: worker.id), "linkc_complete_task", [
            "task_id": task.id, "status": "done", "summary": "Implemented.", "close_session": true
        ])
        XCTAssertFalse(res.isError, res.text)
        coordinator.processPendingMessages(workspacePath: ws)
        XCTAssertNotNil(coordinator.store.session(id: worker.id), "still finishing its turn")

        coordinator.store.updateState(id: worker.id, to: .finished)
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNil(coordinator.store.session(id: worker.id), "closed once its turn ended")
        XCTAssertNotNil(coordinator.store.session(id: mine.id))
    }

    /// A user's own session that reports with `close_session` keeps running: only a worker
    /// linkC launched is ever closed.
    @MainActor
    func testASessionTheUserOpenedThatReportsWithCloseSessionStaysOpen() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let mine = try coordinator.newSession(cwd: ws, agent: .codex)
        _ = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: mine.id, to: .finished)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: mine.id)

        _ = try mcpCall(closeServer(coordinator, workspace: ws, as: .codex, session: mine.id), "linkc_complete_task", [
            "task_id": task.id, "status": "done", "summary": "Implemented.", "close_session": true
        ])
        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertNotNil(coordinator.store.session(id: mine.id))
        XCTAssertNotNil(try closeRequest(inbox, task).refusal)
    }

    @MainActor
    func testRerouteExcludesDelegatorAndMovesToAnotherPeer() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: .ready)
        let cursorSession = try coordinator.newSession(cwd: ws, agent: .cursor)
        coordinator.store.updateState(id: cursorSession.id, to: Self.turnOver)

        let task = try inbox.createTask(from: .claude, to: .cursor, prompt: "Refactor router", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: cursorSession.id)

        coordinator.terminals.sendInput(sessionId: cursorSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: cursorSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: cursorSession.id))
        let copy = try XCTUnwrap(inbox.openTasks().first { $0.hop == 1 })

        XCTAssertNotEqual(copy.toAgent, .claude)
    }

    @MainActor
    func testRerouteExcludesDelegatorAndNotifiesIfNoPeerLeft() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let scriptPath = tempDir.appendingPathComponent("mock_agent.sh").path
        let coordinator = makeCoordinator(agentPathResolver: { agent in
            if agent == .claude || agent == .cursor { return scriptPath }
            return nil
        })
        defer { coordinator.shutdown() }

        let claudeSession = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: claudeSession.id, to: .ready)
        let cursorSession = try coordinator.newSession(cwd: ws, agent: .cursor)
        coordinator.store.updateState(id: cursorSession.id, to: Self.turnOver)

        let task = try inbox.createTask(from: .claude, to: .cursor, prompt: "Refactor router", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: cursorSession.id)

        coordinator.terminals.sendInput(sessionId: cursorSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: cursorSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: cursorSession.id))

        let openTasks = try inbox.openTasks()
        XCTAssertFalse(openTasks.contains(where: { $0.hop == 1 }), "No hop-1 task should be created since no peer is left")

        let claudeInbound = try inbox.fetchPending().filter { $0.toAgent == .claude }
        let notice = try XCTUnwrap(claudeInbound.first)
        XCTAssertEqual(notice.kind, .notice)
        XCTAssertTrue(notice.prompt.contains("Cursor Agent reached usage limit"), notice.prompt)
        XCTAssertFalse(notice.prompt.contains("Free fallback model"), notice.prompt)
    }

    @MainActor
    func testRerouteNeverSelectsFreebuff() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let scriptPath = tempDir.appendingPathComponent("mock_agent.sh").path
        let coordinator = makeCoordinator(agentPathResolver: { agent in
            if agent == .cursor || agent == .freebuff { return scriptPath }
            return nil
        })
        defer { coordinator.shutdown() }

        let cursorSession = try coordinator.newSession(cwd: ws, agent: .cursor)
        coordinator.store.updateState(id: cursorSession.id, to: Self.turnOver)
        let task = try inbox.createTask(from: .claude, to: .cursor, prompt: "Refactor router", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: cursorSession.id)

        coordinator.terminals.sendInput(sessionId: cursorSession.id, text: "Rate limit reached\n")
        let outputReady = try await waitUntil {
            coordinator.terminals.session(id: cursorSession.id)?.recentOutput(lines: 10).contains("Rate limit reached") ?? false
        }
        XCTAssertTrue(outputReady)

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: cursorSession.id))
        XCTAssertFalse(try inbox.openTasks().contains(where: { $0.hop == 1 }),
                       "Freebuff must not be chosen as an automatic fallback")
    }

    @MainActor
    func testTurnEndedWithoutReportIsDebouncedByQuietPeriod() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }

        let codexSession = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "test task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: codexSession.id)
        // Already nudged, so the turn end the debounce reads tells the delegator.
        try inbox.markUnreportedTurnEndNudged(taskId: task.id, at: currentTime)
        coordinator.store.updateState(id: codexSession.id, to: .working)

        coordinator.terminals.sendInput(sessionId: codexSession.id, text: "Some output\n")
        _ = try await waitUntil {
            coordinator.terminals.session(id: codexSession.id)?.recentOutput(lines: 10).contains("Some output") ?? false
        }

        coordinator.sampleAgentStates()

        coordinator.terminals.sendInput(sessionId: codexSession.id, text: "\u{1b}[2J\u{1b}[H")
        _ = try await waitUntil {
            let out = coordinator.terminals.session(id: codexSession.id)?.recentOutput(lines: 10) ?? ""
            return out.isEmpty || out == "\u{1b}[2J\u{1b}[H"
        }

        coordinator.sampleAgentStates()

        let session = try XCTUnwrap(coordinator.store.session(id: codexSession.id))
        XCTAssertEqual(session.state, SessionState.working)
        var msgs = try inbox.load().messages
        XCTAssertEqual(msgs.count, 0)

        currentTime = currentTime.addingTimeInterval(5.1)
        coordinator.sampleAgentStates()

        let finishedSession = try XCTUnwrap(coordinator.store.session(id: codexSession.id))
        XCTAssertEqual(finishedSession.state, SessionState.finished)
        msgs = try inbox.load().messages
        XCTAssertEqual(msgs.count, 1)
        let msg = try XCTUnwrap(msgs.first)
        XCTAssertEqual(msg.kind, .completion)
        XCTAssertTrue(msg.prompt.contains("turn ended without a report"))
    }

    @MainActor
    func testAnIdleStretchCutShortByAnotherStateDoesNotEndTheNextTasksTurn() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }

        let codexSession = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "test task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: codexSession.id)

        // Working with no activity line: an idle stretch starts, then something else takes the
        // session out of the working state before the quiet period ends.
        coordinator.store.updateState(id: codexSession.id, to: .working)
        coordinator.sampleAgentStates()
        currentTime = currentTime.addingTimeInterval(1)
        coordinator.store.updateState(id: codexSession.id, to: .ready)
        coordinator.sampleAgentStates()

        // Much later the next delivery marks it working; its first idle poll is a new stretch.
        currentTime = currentTime.addingTimeInterval(100)
        coordinator.store.updateState(id: codexSession.id, to: .working)
        coordinator.sampleAgentStates()

        XCTAssertEqual(coordinator.store.session(id: codexSession.id)?.state, .working)
        XCTAssertFalse(try inbox.load().messages.contains { $0.prompt.contains("turn ended without a report") })
    }

    /// Draws a captured Codex frame on `sessionId`'s screen, standing in for what the CLI shows.
    @MainActor
    private func showCodexScreen(
        _ name: String, on sessionId: String, of coordinator: AppCoordinator,
        replacing marker: String? = nil, with row: String = ""
    ) throws {
        let term = try XCTUnwrap(coordinator.terminals.session(id: sessionId))
        term.terminalView.getTerminal().resize(cols: 120, rows: ScreenFixture.height)
        term.terminalView.feed(text: try CodexScreenFixture.terminalInput(name, replacing: marker, with: row))
    }

    /// Codex drew a tip under its status row 30 seconds into a turn; linkC read the turn as ended
    /// five seconds later and told the delegator, while Codex went on to finish and report.
    @MainActor
    func testACodexTurnWithATipUnderItsStatusRowIsNotReadAsEnded() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "long task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: session.id, to: .working)
        try showCodexScreen("codex-0.159-working-tip-under-status", on: session.id, of: coordinator)

        for _ in 0..<12 {
            coordinator.sampleAgentStates()
            currentTime = currentTime.addingTimeInterval(1)
        }

        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .working)
        XCTAssertTrue(try inbox.load().messages.isEmpty, "no turn-end line while the status row is up")
    }

    /// A brief pasted while Codex was still starting its tool servers sat under "Waiting for
    /// startup" for more than five seconds; linkC read that as the turn ended, with the task
    /// still only delivered.
    @MainActor
    func testACodexBriefWaitingForStartupIsNotReadAsAnEndedTurn() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        var currentTime = Date(timeIntervalSince1970: 1000)
        let coordinator = makeCoordinator(turnEndQuietPeriod: 5.0, now: { currentTime })
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: ws, agent: .codex)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "fresh task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: session.id)
        coordinator.store.updateState(id: session.id, to: .working)
        try showCodexScreen("codex-0.159-waiting-for-startup", on: session.id, of: coordinator)

        for _ in 0..<12 {
            coordinator.sampleAgentStates()
            currentTime = currentTime.addingTimeInterval(1)
        }

        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .working)
        XCTAssertTrue(try inbox.load().messages.isEmpty, "no turn-end line while the brief waits for startup")
    }

    // MARK: - Inbox reads per relay pass

    /// A steady workspace: a settled task, the completion line it left for a delegator with no
    /// session here (so the line stays queued, untouched, every tick), and a worker so the reaper
    /// reads too. A relay pass over it changes nothing — the case that used to open, lock, read
    /// and decode `inbox.json` once per stage, plus once per queued line. Returns the worker's id.
    @MainActor
    @discardableResult
    private func makeQuietWorkspace(_ coordinator: AppCoordinator, inbox: InboxStore, ws: String) throws -> String {
        let worker = try coordinator.newSession(cwd: ws, agent: .codex, asWorker: true)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "settled", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))
        try inbox.acceptUnverifiedAndNotify(taskId: task.id, notifyBody: "done (unverified)")
        return worker.id
    }

    @MainActor
    func testRelayPassesOverAnUnchangedInboxReadItFromDiskAtMostOnce() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        try makeQuietWorkspace(coordinator, inbox: inbox, ws: ws)
        let before = StateFileReadCounter.shared.count(path: inbox.inboxURL.path)

        let passes = 6
        for _ in 0..<passes { coordinator.processPendingMessages(workspacePath: ws) }

        let loads = StateFileReadCounter.shared.count(path: inbox.inboxURL.path) - before
        XCTAssertLessThanOrEqual(loads, 1, "\(passes) relay passes over a file that never changed read it from disk \(loads) times")
        let settled = try inbox.load()
        XCTAssertEqual(settled.tasks.map(\.state), [.done], "the passes were no-ops, so the count is the cost of doing nothing")
        XCTAssertEqual(settled.messages.filter { $0.status == .queued }.count, 1)
    }

    @MainActor
    func testARelayPassActsOnAChangeAnotherProcessMadeSinceThePreviousPass() throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let workerId = try makeQuietWorkspace(coordinator, inbox: inbox, ws: ws)
        coordinator.processPendingMessages(workspacePath: ws)

        // `linkc-mcp` replaces the file: the worker has reported a task done.
        let reported = TaskRecord(
            fromAgent: .claude, toAgent: .codex, assigneeSessionId: workerId, prompt: "reported elsewhere",
            state: .reported, report: TaskReport(status: "done", summary: "ok")
        )
        var changed = try inbox.load()
        changed.tasks.append(reported)
        try ForeignInboxWriter.replace(changed, in: inbox)

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: reported.id)?.state, .done, "the pass must see the other process's write and settle the task")
    }

    /// A delegator outside linkC can ask to close its worker in a folder where linkC has no session left:
    /// the request is still answered (the worker is already gone), not left pending.
    @MainActor
    func testACloseRequestIsAnsweredInAFolderWithNoSessionLeft() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "GONE")
        try inbox.cancelTask(taskId: task.id, reason: "not needed")
        _ = try inbox.requestClose(taskId: task.id, by: .delegator)

        coordinator.reapIdleWorkers(workspacePath: ws, inboxStore: inbox)

        XCTAssertFalse(try closeRequest(inbox, task).isPending, "the request was never answered")
    }

    // MARK: - Pinned tasks (`linkc --task`)

    /// A task pinned to a session goes to that session, even while another idle session of the same
    /// agent, first in line, could carry it.
    @MainActor
    func testAPinnedTaskIsDeliveredOnlyToItsSession() async throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let other = try coordinator.newSession(cwd: ws, agent: .codex)
        let pinned = try coordinator.newSession(cwd: ws, agent: .codex)
        for session in [other, pinned] {
            coordinator.store.updateState(id: session.id, to: .ready)
            try await waitForPasteReady(coordinator, sessionId: session.id)
        }
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: pinned.id, prompt: "carry", files: [])

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: task.id)?.assigneeSessionId, pinned.id)
    }

    /// A pinned task waits for its own session and never launches one.
    @MainActor
    func testAPinnedTaskWaitsForItsBusySessionAndLaunchesNone() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let pinned = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: pinned.id, to: .working)
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: pinned.id, prompt: "carry", files: [])

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(coordinator.store.sessions.map(\.id), [pinned.id], "no session was launched for it")
        XCTAssertEqual(try inbox.task(id: task.id)?.state, .queued)
    }

    @MainActor
    func testAPinnedTaskWhoseSessionEndedExpires() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: "GONE", prompt: "carry", files: [])

        coordinator.processPendingMessages(workspacePath: ws)

        let after = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertEqual(after.state, .expired)
        XCTAssertEqual(after.cancelReason, "its session ended before the task was delivered")
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "no session was launched for it")
    }

    /// The pinned session still listed but ended (its terminal gone) counts as gone too.
    @MainActor
    func testAPinnedTaskWhoseSessionIsListedAsEndedExpires() throws {
        let ws = (tempDir.path as NSString).standardizingPath
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        _ = coordinator.store.create(cwd: ws, title: "ended", id: "ENDED", agentKind: .codex)
        coordinator.store.updateState(id: "ENDED", to: .ended)
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: "ENDED", prompt: "carry", files: [])

        coordinator.processPendingMessages(workspacePath: ws)

        XCTAssertEqual(try inbox.task(id: task.id)?.state, .expired)
        XCTAssertEqual(coordinator.store.sessions.map(\.id), ["ENDED"], "no session was launched for it")
    }

    // MARK: - Known projects (spec 2026-11-11 cross-project §4)

    @MainActor
    func testSweepPublishesTheSessionsProject() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "idle", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)

        await coordinator.runSweepTickForTests()

        let projects = try file.read()
        XCTAssertEqual(projects.count, 1)
        XCTAssertEqual(projects[0].path, ProjectPath.canonical(tempDir.path))
        XCTAssertEqual(projects[0].sessions.map(\.id), ["L1"])
        XCTAssertEqual(projects[0].sessions.first?.activity, .idle)
    }

    /// The action line comes from the session's terminal, which the app reads: the sweep publishes
    /// what the app's reader returns.
    @MainActor
    func testSweepPublishesTheActionTheAppReads() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "busy", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .working)
        coordinator.sessionAction = { $0.id == "L1" ? "Running the full test suite" : nil }

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.read().first?.sessions.first?.action, "Running the full test suite")
    }

    /// The subagents a session's transcript shows running are counted in its row.
    @MainActor
    func testSweepPublishesTheSessionsRunningSubagents() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "fan-out", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .finished)
        let transcript = tempDir.appendingPathComponent("t.jsonl")
        let spawn = """
        {"type":"assistant","timestamp":"\(Date().formatted(.iso8601))","message":{"content":[\
        {"type":"tool_use","id":"toolu_A","name":"Agent",\
        "input":{"description":"Survey","subagent_type":"Explore","prompt":"..."}}]}}
        """
        try (spawn + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: transcript.path)
        tracker.refreshSession("L1")
        coordinator.usageTracker = tracker

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.read().first?.sessions.first?.subagents, 1)
    }

    /// The sweep publishes the title the app's sidebar row reads, not the session's folder name.
    @MainActor
    func testSweepPublishesTheTitleTheAppResolves() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "folder", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        coordinator.sessionTitles = { ["L1": "Fix the glyphs"] }

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.read().first?.sessions.first?.title, "Fix the glyphs")
    }

    /// A Claude session's status line names the model it runs now; the sweep publishes that one.
    @MainActor
    func testSweepPublishesTheModelTheStatusLineNames() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "switched", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        coordinator.sessionStatuses.accept(
            sessionId: "L1", body: Data(#"{"model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"}}"#.utf8))

        await coordinator.runSweepTickForTests()

        // The id, as the launch model is published: one format for every reader of the file.
        XCTAssertEqual(try file.read().first?.sessions.first?.model, "claude-opus-5-5")
    }

    /// A Claude session's status line says when its prompt cache goes cold; the sweep publishes it.
    @MainActor
    func testSweepPublishesWhenTheStatusLineSaysTheCacheGoesCold() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "warm", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .finished)
        coordinator.sessionStatuses.accept(
            sessionId: "L1", body: Data(#"{"prompt_cache":{"warm":true,"expires_at":1790003600}}"#.utf8))

        await coordinator.runSweepTickForTests()

        let open = try XCTUnwrap(try file.read().first?.sessions.first)
        XCTAssertEqual(open.cacheExpiresAt, "2026-09-21T15:13:20Z")
        XCTAssertNil(open.cacheEstimate)
    }

    /// A Claude session's status line says how full its context window is; the sweep publishes it.
    @MainActor
    func testSweepPublishesTheContextUseTheStatusLineReports() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "long", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        coordinator.sessionStatuses.accept(
            sessionId: "L1", body: Data(#"{"context_window":{"context_window_size":200000,"used_percentage":72}}"#.utf8))

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.read().first?.sessions.first?.contextPercent, 72)
    }

    /// The app's readings of other agents' plans (Codex's) go beside the projects.
    @MainActor
    func testSweepPublishesThePlanLimitsTheAppReads() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let resets = Date().addingTimeInterval(3600)
        coordinator.agentUsage = {
            [AgentUsage(agent: .codex, windows: [UsageWindow(label: "5h", usedPercent: 81, tokens: nil, resetsAt: resets)],
                        planType: nil, observedAt: Date(), unavailableReason: nil)]
        }

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.writtenLimits(), ["codex": [KnownLimit(label: "5h", percent: 81, resets: resets.formatted(.iso8601))]])
    }

    /// A limit that moves rewrites the file, though no session changed.
    @MainActor
    func testAMovedLimitRewritesTheProjectsFile() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        var percent = 50.0
        coordinator.agentUsage = {
            [AgentUsage(agent: .codex, windows: [UsageWindow(label: "7d", usedPercent: percent, tokens: nil, resetsAt: nil)],
                        planType: nil, observedAt: Date(), unavailableReason: nil)]
        }

        await coordinator.runSweepTickForTests()
        percent = 51
        await coordinator.runSweepTickForTests()

        XCTAssertEqual(coordinator.knownProjectsWriteCount, 2)
        XCTAssertEqual(try file.writtenLimits()["codex"]?.first?.percent, 51)
    }

    /// A Claude session's transcript names its step and its running subagents' steps; the sweep
    /// publishes them.
    @MainActor
    func testSweepPublishesTheStepsAClaudeTranscriptRecords() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "busy", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .working)
        let transcript = tempDir.appendingPathComponent("made-up.jsonl")
        let lines = """
        {"type":"assistant","isSidechain":false,"timestamp":"2026-08-18T04:00:00Z","message":{"content":[{"type":"tool_use","id":"toolu_A","name":"Agent","input":{"description":"Survey","subagent_type":"Explore"}}]}}
        {"type":"assistant","isSidechain":false,"timestamp":"2026-08-18T04:00:01Z","message":{"content":[{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"swift test"}}]}}
        """
        try (lines + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let subagents = tempDir.appendingPathComponent("made-up/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try #"{"toolUseId":"toolu_A"}"#.write(to: subagents.appendingPathComponent("agent-a.meta.json"), atomically: true, encoding: .utf8)
        try (#"{"type":"assistant","isSidechain":true,"timestamp":"2026-08-18T04:00:02Z","message":{"content":[{"type":"tool_use","id":"s1","name":"Read","input":{"file_path":"/p/Card.swift"}}]}}"# + "\n")
            .write(to: subagents.appendingPathComponent("agent-a.jsonl"), atomically: true, encoding: .utf8)
        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: transcript.path)
        tracker.refreshSession("L1")
        coordinator.usageTracker = tracker

        await coordinator.runSweepTickForTests()

        let open = try XCTUnwrap(try file.read().first?.sessions.first)
        XCTAssertEqual(open.step, "$ swift test")
        XCTAssertEqual(open.subagentSteps, [.init(name: "Survey", step: "⊙ Card.swift")])
    }

    /// What an agent's own files say about its session, read off the main actor, reaches its row.
    @MainActor
    func testSweepPublishesWhatTheAgentsReaderReads() async throws {
        struct Fixed: SessionLiveReader {
            func read(_ target: LiveSessionTarget) throws -> SessionLiveDetail {
                SessionLiveDetail(contextPercent: 37, step: "$ make")
            }
        }
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file, liveReaders: [.codex: Fixed()])
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "busy", id: "L1", agentKind: .codex)
        coordinator.store.updateState(id: session.id, to: .working)

        await coordinator.runSweepTickForTests()
        await coordinator.settleLiveDetailsForTests()
        await coordinator.runSweepTickForTests()

        let open = try XCTUnwrap(try file.read().first?.sessions.first)
        XCTAssertEqual(open.contextPercent, 37)
        XCTAssertEqual(open.step, "$ make")
    }

    /// A split pane's context bar reads the percent Claude's status line reports for its session.
    @MainActor
    func testContextPercentIsWhatClaudesStatusLineReports() {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "long", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        XCTAssertNil(coordinator.contextPercent(ofSession: "L1"))

        coordinator.sessionStatuses.accept(
            sessionId: "L1", body: Data(#"{"context_window":{"context_window_size":200000,"used_percentage":72}}"#.utf8))

        XCTAssertEqual(coordinator.contextPercent(ofSession: "L1"), 72)
        XCTAssertNil(coordinator.contextPercent(ofSession: "no-such-session"))
    }

    /// Another agent's context bar reads what its own files say.
    @MainActor
    func testContextPercentIsWhatTheAgentsReaderReads() async {
        struct Fixed: SessionLiveReader {
            func read(_ target: LiveSessionTarget) throws -> SessionLiveDetail {
                SessionLiveDetail(contextPercent: 37)
            }
        }
        let coordinator = makeCoordinator(liveReaders: [.codex: Fixed()])
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "busy", id: "L1", agentKind: .codex)
        coordinator.store.updateState(id: session.id, to: .working)

        await coordinator.runSweepTickForTests()
        await coordinator.settleLiveDetailsForTests()

        XCTAssertEqual(coordinator.contextPercent(ofSession: "L1"), 37)
    }

    /// Every agent whose own records linkC can read has its reader; the rest have none, and publish
    /// nothing first-hand.
    @MainActor
    func testTheAppReadsTheRecordsOfEveryAgentThatKeepsThem() {
        let readers = AppCoordinator.liveReaders(home: tempDir)
        XCTAssertEqual(Set(readers.keys), [.codex, .opencode, .cursor, .grok, .agy])
    }

    /// The agent's own conversation id linkC passed it (OpenCode's) reaches its reader.
    @MainActor
    func testTheReaderIsHandedTheConversationIdLinkCPassedTheAgent() async throws {
        final class Recording: SessionLiveReader, @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [String?] = []
            var seen: [String?] { lock.withLock { ids } }
            func read(_ target: LiveSessionTarget) throws -> SessionLiveDetail {
                lock.withLock { ids.append(target.agentSessionId) }
                return SessionLiveDetail()
            }
        }
        let recording = Recording()
        let coordinator = makeCoordinator(liveReaders: [.opencode: recording])
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "oc", id: "L1", agentKind: .opencode,
                                               claudeSessionId: "ses_made_up")
        coordinator.store.updateState(id: session.id, to: .working)

        await coordinator.runSweepTickForTests()
        await coordinator.settleLiveDetailsForTests()

        XCTAssertEqual(recording.seen, ["ses_made_up"])
    }

    @MainActor
    func testProjectsFileIsRewrittenOnlyWhenContentsChange() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "idle", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)

        await coordinator.runSweepTickForTests()
        XCTAssertEqual(coordinator.knownProjectsWriteCount, 1)

        await coordinator.runSweepTickForTests()
        XCTAssertEqual(coordinator.knownProjectsWriteCount, 1, "unchanged contents must not rewrite the file")
    }

    @MainActor
    func testShutdownRemovesTheProjectsFile() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        let session = coordinator.store.create(cwd: tempDir.path, title: "idle", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        await coordinator.runSweepTickForTests()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))

        coordinator.shutdown()

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// A sidebar project with no session of its own still gets a worker when its inbox has open work.
    @MainActor
    func testASidebarProjectWithOpenWorkGetsAWorker() async throws {
        let project = tempDir.appendingPathComponent("sidebar-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let folder = ProjectPath.canonical(project.path)
        let clock = ManualClock()
        let coordinator = makeCoordinator(
            sweepClock: clock,
            sidebarProjects: { [folder] }
        )
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        _ = try InboxStore(workspaceRoot: folder).createTask(from: .claude, to: .codex, prompt: "carry", files: [])

        try coordinator.start()

        let served = try await waitUntil {
            coordinator.store.sessions.contains { $0.cwd == folder && $0.agentKind == .codex && $0.isWorker }
        }
        XCTAssertTrue(served, "sidebar project with open work never got a worker")
    }

    /// A task delegated into a new worktree starts its worker in that worktree, not in the project that sent it,
    /// even though no session, MCP server or sidebar entry names the worktree yet.
    @MainActor
    func testATaskSentToANewWorktreeGetsAWorkerInThatWorktree() async throws {
        let project = tempDir.appendingPathComponent("wt-project", isDirectory: true)
        let worktree = project.appendingPathComponent(".worktrees/feat-x", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let projectPath = ProjectPath.canonical(project.path)
        let worktreePath = ProjectPath.canonical(worktree.path)
        let coordinator = makeCoordinator(
            sweepClock: ManualClock(),
            sidebarProjects: { [projectPath] }
        )
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let task = try InboxStore(workspaceRoot: worktreePath).createTask(
            from: .claude, to: .codex, prompt: "carry", files: [], fromProject: projectPath, worktreePath: worktreePath)
        try InboxStore(workspaceRoot: projectPath).recordSent(SentTask(taskId: task.id, project: worktreePath, open: true))

        try coordinator.start()

        let served = try await waitUntil {
            coordinator.store.sessions.contains { $0.cwd == worktreePath && $0.agentKind == .codex && $0.isWorker }
        }
        XCTAssertTrue(served, "no worker was started in the worktree")
        XCTAssertFalse(coordinator.store.sessions.contains { $0.cwd == projectPath },
                       "the project that sent the task gets no worker for it")
    }

    /// The worktree a task was sent to is removed while the task is open: the delegating session is told through
    /// the usual completion line, once, though the task's own inbox went with the folder.
    @MainActor
    func testTheDelegatorIsToldWhenTheWorktreeItsTaskWasSentToIsRemoved() async throws {
        let project = tempDir.appendingPathComponent("lost-project", isDirectory: true)
        let worktree = project.appendingPathComponent(".worktrees/feat-x", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let projectPath = ProjectPath.canonical(project.path)
        let worktreePath = ProjectPath.canonical(worktree.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let asker = try coordinator.newSession(cwd: projectPath, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: asker.id)
        let task = try InboxStore(workspaceRoot: worktreePath).createTask(
            from: .claude, to: .codex, fromSessionId: asker.id, prompt: "Implement it", files: [],
            fromProject: projectPath, worktreePath: worktreePath)
        try InboxStore(workspaceRoot: projectPath).recordSent(SentTask(
            taskId: task.id, project: worktreePath, fromSessionId: asker.id, fromAgent: .claude, toAgent: .codex, open: true))
        try FileManager.default.removeItem(at: worktree)

        await coordinator.runSweepTickForTests()
        coordinator.processPendingMessages(workspacePath: projectPath)

        let told = try await waitUntil {
            coordinator.terminals.session(id: asker.id)?.recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)] failed") ?? false
        }
        XCTAssertTrue(told, "the delegating session was not told its task is gone")
        let output = coordinator.terminals.session(id: asker.id)?.recentOutput(lines: 20) ?? ""
        XCTAssertTrue(output.contains("no longer exists"), output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreePath), "telling it must not bring the folder back")
    }

    // MARK: - Cross-project notice forwarding (spec 2026-11-11 §5.5)

    @MainActor
    func testCompletionOfATaskFromAnotherProjectIsPastedAtHome() async throws {
        let home = tempDir.appendingPathComponent("home")
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let homePath = ProjectPath.canonical(home.path)
        let awayPath = ProjectPath.canonical(away.path)
        let homeInbox = InboxStore(workspaceRoot: homePath)
        let awayInbox = InboxStore(workspaceRoot: awayPath)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let asker = try coordinator.newSession(cwd: homePath, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: asker.id)
        let worker = try coordinator.newSession(cwd: awayPath, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        // The worker takes paste too, so a completion pasted into it by mistake would be printed, not held.
        try await waitForPasteReady(coordinator, sessionId: worker.id)

        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: asker.id, prompt: "What is the ledger?", files: [],
            fromProject: homePath
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: awayPath, fromSessionId: asker.id))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "double-entry"))

        coordinator.processPendingMessages(workspacePath: awayPath)
        coordinator.processPendingMessages(workspacePath: homePath)

        let pastedHome = try await waitUntil {
            coordinator.terminals.session(id: asker.id)?.recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)]") ?? false
        }
        XCTAssertTrue(pastedHome, "completion must reach the home session")
        let awayOut = coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 20) ?? ""
        XCTAssertFalse(awayOut.contains("[linkC task \(task.shortId)]"), "must not paste into the away worker")
        XCTAssertEqual(try awayInbox.load().messages.first { $0.taskId == task.id }?.status, .delivered)
    }

    /// The report sits after the marker line, so neither forwarding nor the loop guard that refuses a body
    /// beginning with a marker may touch it: home receives the same text and pastes all of it.
    @MainActor
    func testAForwardedCompletionKeepsTheWorkersReportAndIsPastedWhole() async throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        // Every session runs this agent, so the file collects what the asking session was sent (nothing is sent to the worker).
        let capture = tempDir.appendingPathComponent("received-input")
        let script = tempDir.appendingPathComponent("mock_agent.sh")
        try "#!/bin/sh\nstty raw -echo\nprintf '\\033[?2004h'\nexec /usr/bin/tee -a '\(capture.path)'\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let asker = try coordinator.newSession(cwd: home, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: asker.id)
        let worker = try coordinator.newSession(cwd: away, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        let task = try answeredAwayQuestion(
            coordinator, home: home, away: away, homeInbox: homeInbox, awayInbox: awayInbox,
            askerId: asker.id, workerId: worker.id)
        let expected = "[linkC task \(task.shortId)] done (unverified)\n<report from=\"codex\">\ndouble-entry\n</report>"
        XCTAssertEqual(try awayInbox.load().messages.first { $0.taskId == task.id }?.prompt, expected)

        coordinator.processPendingMessages(workspacePath: away)

        let forwarded = try XCTUnwrap(homeInbox.load().messages.first { $0.taskId == task.id })
        XCTAssertEqual(forwarded.prompt, expected, "forwarding copies the composed text as it is")
        XCTAssertEqual(forwarded.kind, .completion)

        coordinator.processPendingMessages(workspacePath: home)

        let received = try await waitUntil {
            (try? String(contentsOf: capture, encoding: .utf8))?.hasSuffix("\u{1b}[201~\r") ?? false
        }
        XCTAssertTrue(received, "the whole block must reach the asking session")
        XCTAssertEqual(try String(contentsOf: capture, encoding: .utf8), "\u{1b}[200~" + expected + "\u{1b}[201~\r", "as one paste and one Return")
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: asker.id), [expected])
    }

    @MainActor
    func testForwardedCompletionFallsBackToAnotherLiveClaudeAtHome() async throws {
        let home = tempDir.appendingPathComponent("home")
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let homePath = ProjectPath.canonical(home.path)
        let awayPath = ProjectPath.canonical(away.path)
        let homeInbox = InboxStore(workspaceRoot: homePath)
        let awayInbox = InboxStore(workspaceRoot: awayPath)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let ended = try coordinator.newSession(cwd: homePath, agent: .claude)
        coordinator.store.updateState(id: ended.id, to: .ended)
        let other = try coordinator.newSession(cwd: homePath, agent: .claude)
        coordinator.store.updateState(id: other.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: other.id)
        let worker = try coordinator.newSession(cwd: awayPath, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)

        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: ended.id, prompt: "q", files: [],
            fromProject: homePath
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: awayPath, fromSessionId: ended.id))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "answer"))

        coordinator.processPendingMessages(workspacePath: awayPath)
        coordinator.processPendingMessages(workspacePath: homePath)

        let pasted = try await waitUntil {
            coordinator.terminals.session(id: other.id)?.recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)]") ?? false
        }
        XCTAssertTrue(pasted)
    }

    @MainActor
    func testReceiveForwardedBeforePassDedupesAndStillMarksAwayDelivered() throws {
        let home = tempDir.appendingPathComponent("home")
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let homePath = ProjectPath.canonical(home.path)
        let awayPath = ProjectPath.canonical(away.path)
        let homeInbox = InboxStore(workspaceRoot: homePath)
        let awayInbox = InboxStore(workspaceRoot: awayPath)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let asker = try coordinator.newSession(cwd: homePath, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        let worker = try coordinator.newSession(cwd: awayPath, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)

        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: asker.id, prompt: "q", files: [],
            fromProject: homePath
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: awayPath, fromSessionId: asker.id))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "answer"))
        // Settle so the completion lands in away's queue.
        XCTAssertFalse(coordinator.settleResolvableTasks(workspacePath: awayPath, inboxStore: awayInbox))
        let original = try XCTUnwrap(awayInbox.fetchPending().first { $0.taskId == task.id })

        // Crash between forward and mark-delivered: home already has a copy.
        XCTAssertTrue(try homeInbox.receiveForwarded(original))
        coordinator.processPendingMessages(workspacePath: awayPath)

        let homeCopies = try homeInbox.load().messages.filter { $0.taskId == task.id && $0.kind == .completion }
        XCTAssertEqual(homeCopies.count, 1)
        XCTAssertEqual(try awayInbox.load().messages.first { $0.id == original.id }?.status, .delivered)
    }

    @MainActor
    func testForwardFailsWhenHomeFolderIsGone() throws {
        let home = tempDir.appendingPathComponent("home-gone")
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let homePath = ProjectPath.canonical(home.path)
        let awayPath = ProjectPath.canonical(away.path)
        let awayInbox = InboxStore(workspaceRoot: awayPath)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let worker = try coordinator.newSession(cwd: awayPath, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)

        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: "gone", prompt: "q", files: [],
            fromProject: homePath
        )
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "answer"))
        XCTAssertFalse(coordinator.settleResolvableTasks(workspacePath: awayPath, inboxStore: awayInbox))
        try FileManager.default.removeItem(at: home)

        coordinator.processPendingMessages(workspacePath: awayPath)

        XCTAssertEqual(try awayInbox.load().messages.first { $0.taskId == task.id }?.status, .failed)
    }

    @MainActor
    func testLocalTaskCompletionIsStillDeliveredLocally() async throws {
        let ws = ProjectPath.canonical(tempDir.path)
        let inbox = InboxStore(workspaceRoot: ws)
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let asker = try coordinator.newSession(cwd: ws, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        try await waitForPasteReady(coordinator, sessionId: asker.id)
        let worker = try coordinator.newSession(cwd: ws, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)

        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: asker.id, prompt: "local", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))

        coordinator.processPendingMessages(workspacePath: ws)

        let pasted = try await waitUntil {
            coordinator.terminals.session(id: asker.id)?.recentOutput(lines: 20)
                .contains("[linkC task \(task.shortId)]") ?? false
        }
        XCTAssertTrue(pasted)
    }

    // MARK: - Cross-project review fixes

    /// Two empty project folders, `home` (where the question was asked) and `away` (where it is carried).
    private func makeHomeAndAway() throws -> (home: String, away: String, homeInbox: InboxStore, awayInbox: InboxStore) {
        let home = tempDir.appendingPathComponent("home")
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let homePath = ProjectPath.canonical(home.path)
        let awayPath = ProjectPath.canonical(away.path)
        return (homePath, awayPath, InboxStore(workspaceRoot: homePath), InboxStore(workspaceRoot: awayPath))
    }

    /// A question from `home`'s claude session `askerId`, delivered to the codex `worker` in `away` and
    /// answered, with the completion notice settled into `away`'s queue. Returns the task.
    @MainActor
    private func answeredAwayQuestion(
        _ coordinator: AppCoordinator, home: String, away: String,
        homeInbox: InboxStore, awayInbox: InboxStore, askerId: String, workerId: String
    ) throws -> TaskRecord {
        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: askerId, prompt: "What is the ledger?", files: [],
            fromProject: home, isQuestion: true
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: askerId))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: workerId)
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "double-entry"))
        XCTAssertFalse(coordinator.settleResolvableTasks(workspacePath: away, inboxStore: awayInbox))
        return task
    }

    @MainActor
    private func printed(_ marker: String, by sessionId: String, in coordinator: AppCoordinator, iterations: Int = TestWait.polls) async throws -> Bool {
        try await waitUntil({
            coordinator.terminals.session(id: sessionId)?.recentOutput(lines: 20).contains(marker) ?? false
        }, iterations: iterations)
    }

    /// The record of a task sent to another folder stays open until its report or end has gone home, and
    /// closes then: a folder removed afterwards lost nothing.
    @MainActor
    func testTheRecordOfASentTaskClosesWhenItsReportGoesHome() throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try awayInbox.createTask(from: .claude, to: .codex, fromSessionId: "D1", prompt: "Do it", files: [], fromProject: home)
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: "D1", fromAgent: .claude, toAgent: .codex, open: true))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: "W1")
        try awayInbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "did it"))
        XCTAssertFalse(coordinator.settleResolvableTasks(workspacePath: away, inboxStore: awayInbox))
        XCTAssertEqual(try homeInbox.sentTasks().first?.open, true, "its report has not gone home yet")

        XCTAssertFalse(coordinator.forwardNoticesHome(workspacePath: away, inboxStore: awayInbox))

        XCTAssertEqual(try homeInbox.sentTasks().first?.open, false)
        XCTAssertEqual(try homeInbox.fetchPending().filter { $0.taskId == task.id }.count, 1, "the report is home")
    }

    @MainActor
    func testTheRecordOfASentTaskClosesWhenItsFailureGoesHome() throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try awayInbox.createTask(from: .claude, to: .codex, fromSessionId: "D1", prompt: "Do it", files: [], fromProject: home)
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: "D1", fromAgent: .claude, toAgent: .codex, open: true))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: "W1")
        try awayInbox.failTaskAndNotify(taskId: task.id, reason: "the session ended", notifyBody: "failed — the session ended")

        XCTAssertFalse(coordinator.forwardNoticesHome(workspacePath: away, inboxStore: awayInbox))

        XCTAssertEqual(try homeInbox.sentTasks().first?.open, false)
    }

    /// A notice about a task that is still working (a stuck one) says nothing of its end.
    @MainActor
    func testANoticeAboutATaskStillOpenLeavesItsRecordOpen() throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let task = try awayInbox.createTask(from: .claude, to: .codex, fromSessionId: "D1", prompt: "Do it", files: [], fromProject: home)
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: "D1", fromAgent: .claude, toAgent: .codex, open: true))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: "W1")
        _ = try awayInbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: task.id, body: "stuck — still working")

        XCTAssertFalse(coordinator.forwardNoticesHome(workspacePath: away, inboxStore: awayInbox))

        XCTAssertEqual(try homeInbox.sentTasks().first?.open, true)
        XCTAssertEqual(try homeInbox.fetchPending().filter { $0.taskId == task.id }.count, 1, "the notice itself went home")
    }

    /// A rerouted copy is the same question from the same project, and the sender's pointer follows it, so
    /// its answer still finds the session that asked.
    @MainActor
    func testARerouteOfACrossProjectTaskKeepsItsReturnAddressAndTheSendersPointerFollowsIt() async throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let first = try coordinator.newSession(cwd: home, agent: .codex)
        coordinator.store.updateState(id: first.id, to: .ready)
        let asker = try coordinator.newSession(cwd: home, agent: .codex)
        coordinator.store.updateState(id: asker.id, to: .ready)
        // Both take paste, so the answer reaches the asker whole and one pasted into `first` by mistake would be printed.
        for session in [first, asker] { try await waitForPasteReady(coordinator, sessionId: session.id) }
        let worker = try coordinator.newSession(cwd: away, agent: .claude)
        coordinator.store.updateState(id: worker.id, to: Self.turnOver)
        let peer = try coordinator.newSession(cwd: away, agent: .cursor)
        coordinator.store.updateState(id: peer.id, to: .ready)

        let task = try awayInbox.createTask(
            from: .codex, to: .claude, fromSessionId: asker.id, prompt: "What is the ledger?", files: [],
            fromProject: home, isQuestion: true
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: asker.id, fromAgent: .codex, toAgent: .claude))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.markTaskStarted(taskId: task.id)

        coordinator.terminals.sendInput(sessionId: worker.id, text: "Rate limit reached\n")
        let banner = try await printed("Rate limit reached", by: worker.id, in: coordinator)
        XCTAssertTrue(banner)
        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))

        let copy = try XCTUnwrap(awayInbox.openTasks().first { $0.hop == 1 })
        XCTAssertEqual(copy.toAgent, .cursor)
        XCTAssertEqual(copy.fromProject, home, "the copy still comes from the project that asked")
        XCTAssertTrue(copy.isQuestion, "the copy is still a question")
        XCTAssertEqual(copy.fromSessionId, asker.id)

        let pointers = try homeInbox.sentTasks()
        XCTAssertEqual(pointers.map(\.taskId), [copy.id], "the sender's pointer names the copy, not the cancelled original")
        XCTAssertEqual(pointers.first?.project, away)
        XCTAssertEqual(pointers.first?.fromSessionId, asker.id)
        XCTAssertEqual(pointers.first?.fromAgent, .codex, "still the agent that asked")
        XCTAssertEqual(pointers.first?.toAgent, .cursor, "now the agent the copy is for")
        XCTAssertEqual(pointers.first?.open, true, "a copy is a new task, open again")

        // The copy's worker answers; the answer goes home to the asking session.
        let delivered = try await waitUntil {
            coordinator.processPendingMessages(workspacePath: away)
            return (try? awayInbox.task(id: copy.id))?.state == .delivered
        }
        XCTAssertTrue(delivered)
        try awayInbox.reportTask(taskId: copy.id, report: TaskReport(status: "done", summary: "double-entry"))
        coordinator.processPendingMessages(workspacePath: away)
        coordinator.processPendingMessages(workspacePath: home)

        let line = "[linkC task \(copy.shortId)]"
        let atAsker = try await printed(line, by: asker.id, in: coordinator)
        XCTAssertTrue(atAsker, "the rerouted answer must reach the asking session")
        XCTAssertFalse(coordinator.terminals.session(id: first.id)?.recentOutput(lines: 20).contains(line) ?? true)
    }

    /// With two live claude sessions at home, the answer goes to the one that asked, not the first.
    @MainActor
    func testAForwardedCompletionGoesToTheAskingSessionNotTheFirstLiveOne() async throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let first = try coordinator.newSession(cwd: home, agent: .claude)
        coordinator.store.updateState(id: first.id, to: .ready)
        let asker = try coordinator.newSession(cwd: home, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        // Both take paste, so the answer pasted into `first` by mistake would be printed, not held.
        for session in [first, asker] { try await waitForPasteReady(coordinator, sessionId: session.id) }
        let worker = try coordinator.newSession(cwd: away, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        let task = try answeredAwayQuestion(
            coordinator, home: home, away: away, homeInbox: homeInbox, awayInbox: awayInbox,
            askerId: asker.id, workerId: worker.id
        )

        coordinator.processPendingMessages(workspacePath: away)
        coordinator.processPendingMessages(workspacePath: home)

        let line = "[linkC task \(task.shortId)]"
        let atAsker = try await printed(line, by: asker.id, in: coordinator)
        XCTAssertTrue(atAsker, "the answer belongs to the session that asked")
        XCTAssertFalse(coordinator.terminals.session(id: first.id)?.recentOutput(lines: 20).contains(line) ?? true,
                       "the first live claude session at home did not ask")
    }

    /// The cancel stop notice is for the worker in the folder where it runs; no relay pass sends it home.
    @MainActor
    func testANoticeAddressedToASessionIsNotForwardedHome() async throws {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let asker = try coordinator.newSession(cwd: home, agent: .claude)
        coordinator.store.updateState(id: asker.id, to: .ready)
        let worker = try coordinator.newSession(cwd: away, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        let task = try awayInbox.createTask(
            from: .claude, to: .codex, fromSessionId: asker.id, prompt: "q", files: [], fromProject: home
        )
        try homeInbox.recordSent(SentTask(taskId: task.id, project: away, fromSessionId: asker.id))
        try awayInbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try awayInbox.markTaskStarted(taskId: task.id)
        try awayInbox.cancelTask(taskId: task.id, reason: "no longer needed")
        _ = try awayInbox.enqueue(
            from: .claude, to: .codex, kind: .completion, taskId: task.id, toSessionId: worker.id,
            body: "cancelled: no longer needed. Stop work on it."
        )

        coordinator.processPendingMessages(workspacePath: away)

        let atWorker = try await printed("[linkC task \(task.shortId)] cancelled", by: worker.id, in: coordinator)
        XCTAssertTrue(atWorker, "the stop notice reaches the worker it is for")
        XCTAssertTrue(try homeInbox.load().messages.isEmpty, "and is not forwarded to the sending project")
        XCTAssertFalse(coordinator.terminals.session(id: asker.id)?.recentOutput(lines: 20).contains("cancelled") ?? true)
    }

    // MARK: A notice about another project's task is never pasted in the away folder

    /// The shared setup: `away` holds a live claude session that is not the asker, and an answered
    /// question from `home` whose completion line is addressed to claude.
    @MainActor
    private func awayWithABystanderAndAnAnsweredQuestion(
        _ coordinator: AppCoordinator
    ) async throws -> (home: String, away: String, homeInbox: InboxStore, awayInbox: InboxStore, task: TaskRecord, bystander: Session) {
        let (home, away, homeInbox, awayInbox) = try makeHomeAndAway()
        let bystander = try coordinator.newSession(cwd: away, agent: .claude)
        coordinator.store.updateState(id: bystander.id, to: .ready)
        // It takes paste, so an answer pasted into it by mistake would be printed, not held.
        try await waitForPasteReady(coordinator, sessionId: bystander.id)
        let worker = try coordinator.newSession(cwd: away, agent: .codex)
        coordinator.store.updateState(id: worker.id, to: .ready)
        let task = try answeredAwayQuestion(
            coordinator, home: home, away: away, homeInbox: homeInbox, awayInbox: awayInbox,
            askerId: "home-asker", workerId: worker.id
        )
        return (home, away, homeInbox, awayInbox, task, bystander)
    }

    @MainActor
    func testDispatchMessagesNeverPastesAHomeBoundNoticeIntoTheAwayFolder() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let setup = try await awayWithABystanderAndAnAnsweredQuestion(coordinator)

        coordinator.dispatchMessages(workspacePath: setup.away, inboxStore: setup.awayInbox)

        let pasted = try await printed("[linkC task \(setup.task.shortId)]", by: setup.bystander.id, in: coordinator, iterations: 20)
        XCTAssertFalse(pasted, "a live claude session in away is not the asker")
        XCTAssertEqual(try setup.awayInbox.fetchPending().filter { $0.taskId == setup.task.id }.count, 1,
                       "the notice waits to be forwarded")
    }

    @MainActor
    func testDispatchMessagesSkipsAMessageWhoseTaskCannotBeLookedUp() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let setup = try await awayWithABystanderAndAnAnsweredQuestion(coordinator)
        let broken = InboxStore(workspaceRoot: setup.away, failureInjector: { id in
            id == setup.task.id ? LinkCError.server("injected lookup failure") : nil
        })

        coordinator.dispatchMessages(workspacePath: setup.away, inboxStore: broken)

        let pasted = try await printed("[linkC task \(setup.task.shortId)]", by: setup.bystander.id, in: coordinator, iterations: 20)
        XCTAssertFalse(pasted, "when the task cannot be looked up the message is held, never delivered here")
        XCTAssertEqual(try setup.awayInbox.fetchPending().filter { $0.taskId == setup.task.id }.count, 1)
    }

    @MainActor
    func testAHeldHomeLockDelaysForwardingWithoutPastingInTheAwayFolder() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let setup = try await awayWithABystanderAndAnAnsweredQuestion(coordinator)
        let line = "[linkC task \(setup.task.shortId)]"

        let lockPath = URL(fileURLWithPath: setup.home).appendingPathComponent(".linkc/.inbox.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        XCTAssertGreaterThan(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        coordinator.processPendingMessages(workspacePath: setup.away)
        flock(fd, LOCK_UN)
        close(fd)

        let early = try await printed(line, by: setup.bystander.id, in: coordinator, iterations: 20)
        XCTAssertFalse(early, "forwarding was delayed; the notice must not be pasted in away")
        XCTAssertEqual(try setup.awayInbox.fetchPending().filter { $0.taskId == setup.task.id }.count, 1)

        coordinator.processPendingMessages(workspacePath: setup.away)

        XCTAssertEqual(try setup.homeInbox.load().messages.filter { $0.taskId == setup.task.id }.count, 1, "the next tick forwards it")
        XCTAssertTrue(try setup.awayInbox.fetchPending().filter { $0.taskId == setup.task.id }.isEmpty)
        let late = try await printed(line, by: setup.bystander.id, in: coordinator, iterations: 20)
        XCTAssertFalse(late)
    }

    /// A home inbox that cannot be written is not retried forever: the away copy is failed.
    @MainActor
    func testForwardingFailsTheLocalCopyWhenTheHomeInboxIsCorrupt() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let setup = try await awayWithABystanderAndAnAnsweredQuestion(coordinator)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: setup.home).appendingPathComponent(".linkc/inbox.json"))

        coordinator.processPendingMessages(workspacePath: setup.away)

        XCTAssertEqual(try setup.awayInbox.load().messages.first { $0.taskId == setup.task.id }?.status, .failed)
    }

    // MARK: - Known projects: the sweep

    @MainActor
    func testTheSweepRewritesAProjectsFileThatWasDeleted() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "idle", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        await coordinator.runSweepTickForTests()
        try FileManager.default.removeItem(at: file.url)

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try file.read().first?.sessions.map(\.id), ["L1"], "the file must come back with the same contents")
    }

    @MainActor
    func testAPublisherStateChangeRewritesTheProjectsFile() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer { coordinator.shutdown() }
        let session = coordinator.store.create(cwd: tempDir.path, title: "idle", id: "L1", agentKind: .claude)
        coordinator.store.updateState(id: session.id, to: .ready)
        await coordinator.runSweepTickForTests()
        XCTAssertEqual(try file.read().first?.sessions.first?.activity, .idle)

        coordinator.store.updateState(id: session.id, to: .working)
        await coordinator.runSweepTickForTests()

        XCTAssertEqual(coordinator.knownProjectsWriteCount, 2)
        XCTAssertEqual(try file.read().first?.sessions.first?.activity, .busy)
    }

    /// The file is written after the sweep sampled the sessions, so it never publishes a state the
    /// sampling had already moved on from: an `.error` session whose cooldown is over is ready again.
    @MainActor
    func testTheProjectsFileHoldsTheStatesTheSweepJustSampled() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        defer {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .claude)
        coordinator.store.updateState(id: session.id, to: .error)

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(coordinator.store.session(id: session.id)?.state, .ready, "sampling recovers it")
        XCTAssertEqual(try file.read().first?.sessions.first?.activity, .idle)
    }

    /// A known project with no session and nothing open is left alone; one with open work is relayed.
    @MainActor
    func testAnIdleKnownProjectIsNotRelayedButOneWithOpenWorkIs() async throws {
        let project = tempDir.appendingPathComponent("sidebar-idle", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let folder = ProjectPath.canonical(project.path)
        let coordinator = makeCoordinator(sidebarProjects: { [folder] })
        defer { coordinator.shutdown() }

        // A relay pass for a folder starts by clearing what the last pass noted about it.
        coordinator.relayWork.noteContention(in: folder)
        await coordinator.runSweepTickForTests()
        XCTAssertFalse(coordinator.relayWork.isEmpty, "no open work and no session: the sweep did not relay the folder")

        _ = try InboxStore(workspaceRoot: folder).enqueue(from: .claude, to: .codex, kind: .peerNote, body: "hello")
        await coordinator.runSweepTickForTests()
        XCTAssertTrue(coordinator.relayWork.isEmpty, "open work: the sweep relayed the folder")
    }

    /// OpenCode's free-tier cap is a usage limit on its anonymous pool only. The delegator hears which
    /// model hit it and which free OpenCode models are still usable, and the task is never reported
    /// as a turn that ended without a report.
    @MainActor
    func testOpenCodesFreeCapIsALimitNotATurnThatEndedWithoutAReport() async throws {
        let ws = tempDir.path
        let inbox = InboxStore(workspaceRoot: ws)
        let openCodeModels = AgentModelList(
            models: [
                ListedModel(id: "opencode-go/hy4-flash-free", name: "opencode-go/hy4-flash-free"),
                ListedModel(id: "opencode-go/beam-free", name: "opencode-go/beam-free"),
                ListedModel(id: "opencode/hy4-flash-free", name: "opencode/hy4-flash-free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        let coordinator = makeCoordinator(modelLists: { [.opencode: openCodeModels] })
        defer { coordinator.shutdown() }
        let worker = try coordinator.newSession(cwd: ws, agent: .opencode, mode: .new, model: "opencode/hy4-flash-free", asWorker: true)
        coordinator.store.updateState(id: worker.id, to: .finished)
        let task = try inbox.createTask(from: .claude, to: .opencode, model: "opencode/hy4-flash-free", prompt: "Build task", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: worker.id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.terminals.sendInput(sessionId: worker.id, text: "You’ve used today’s free messages. They reset at 5:59 PM.\n")
        let shown = try await waitUntil {
            coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 10).contains("free messages") ?? false
        }
        XCTAssertTrue(shown, "the mock agent never printed the banner")

        XCTAssertTrue(coordinator.checkLimitsAndReroute(for: worker.id))
        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: worker.id, workspacePath: ws), 0,
                       "a task a limit keeps with its worker is not a turn that ended without a report")

        let limits = try inbox.liveLimits(agent: .opencode)
        XCTAssertEqual(limits.map(\.pool), ["opencode"])
        XCTAssertEqual(limits.first?.reason, "OpenCode free messages used")
        XCTAssertNil(try inbox.isAgentLimited(agent: .opencode, model: "opencode-go/hy4-flash-free"), "Go's free models are not capped")
        let messages = try inbox.load().messages
        XCTAssertFalse(messages.contains { $0.prompt.contains("turn ended without a report") })
        let notices = messages.filter { $0.kind == .notice && $0.toAgent == .claude && $0.taskId == task.id }
        XCTAssertEqual(notices.count, 1)
        let text = try XCTUnwrap(notices.first).prompt
        XCTAssertTrue(text.contains("usage limit on model opencode/hy4-flash-free"), text)
        XCTAssertTrue(text.contains("OpenCode free messages used"), text)
        XCTAssertTrue(text.contains("opencode's OpenCode Go pool (opencode-go/hy4-flash-free, opencode-go/beam-free)"), text)
    }
}


/// Returns scripted verdicts and records each call. With `hold`, every run waits for `release()`. While
/// `holdRepository(by:)` names a holder, every attempt waits as a real one does: it reports the holder, looks
/// again every few milliseconds, and ends with `.stopped` when its task is cancelled. Once the repository is
/// free it asks `mayStart` and, if allowed, runs.
private final class ScriptedVerifier: TaskVerifier, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var repositoryHolder: String?
    private var lockFailure: String?
    private var waits = 0
    private var started = 0
    private var stopped = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var last: (workspace: String, runs: Int)?
    private let hold: Bool
    private let gateVerdict: Verdict
    private let verifyVerdict: Verdict

    init(gate: Verdict = .fixture(passed: true, exit: 1), verify: Verdict = .fixture(passed: true, exit: 0), hold: Bool = false) {
        self.gateVerdict = gate
        self.verifyVerdict = verify
        self.hold = hold
    }

    var calls: [String] { lock.withLock { recorded } }
    /// How many looks found the repository held.
    var waitingCount: Int { lock.withLock { waits } }
    /// How many attempts began.
    var startedWaits: Int { lock.withLock { started } }
    /// How many attempts ended because they were cancelled while waiting.
    var stoppedWaits: Int { lock.withLock { stopped } }

    /// From now on every look finds the repository held by `holder`; nil frees it.
    func holdRepository(by holder: String?) { lock.withLock { repositoryHolder = holder } }

    /// From now on an attempt ends at its first look with a verdict that says the lock could not be taken.
    func failToLock(_ reason: String) { lock.withLock { lockFailure = reason } }

    /// An attempt in the folder `workspace` asks to start only once `runs` others run: attempts that begin together
    /// ask in any order.
    func ask(last workspace: String, after runs: Int) { lock.withLock { last = (workspace, runs) } }

    private func mustWait(_ workspace: URL) -> Bool {
        lock.withLock { last.map { $0.workspace == workspace.lastPathComponent && recorded.count < $0.runs } ?? false }
    }

    private func holderNow() -> String? { lock.withLock { repositoryHolder } }

    func gate(_ verification: Verification, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt {
        await attempt(in: workspace, progress) { await self.record("gate \(workspace.lastPathComponent)"); return self.gateVerdict }
    }

    func verify(_ verification: Verification, sha: String, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt {
        await attempt(in: workspace, progress) { await self.record("verify \(sha.prefix(7))"); return self.verifyVerdict }
    }

    private func attempt(in workspace: URL, _ progress: VerificationProgress, _ run: () async -> Verdict) async -> VerificationAttempt {
        lock.withLock { started += 1 }
        var announced: String?
        if let reason = lock.withLock({ lockFailure }) { return .finished(.notRun(reason: reason)) }
        while true {
            if Task.isCancelled {
                lock.withLock { stopped += 1 }
                return .stopped
            }
            if let holder = holderNow() {
                lock.withLock { waits += 1 }
                if announced != holder {
                    announced = holder
                    progress.repositoryHeld(holder)
                }
            } else if !mustWait(workspace) {
                switch await progress.mayStart() {
                case .start: return .finished(await run())
                case .notNow: break
                case .stop:
                    lock.withLock { stopped += 1 }
                    return .stopped
                }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets every waiting run finish.
    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { held.removeAll() }
            return held
        }
        waiting.forEach { $0.resume() }
    }

    private func record(_ call: String) async {
        guard hold else {
            lock.withLock { recorded.append(call) }
            return
        }
        // Record and park under one lock, so a run counted in `calls` can always be released.
        await withCheckedContinuation { continuation in
            lock.withLock {
                recorded.append(call)
                held.append(continuation)
            }
        }
    }
}

private extension Verdict {
    static func fixture(passed: Bool, sha: String? = nil, exit: Int32? = nil, reason: String? = nil) -> Verdict {
        Verdict(passed: passed, sha: sha, exitStatus: exit, reason: reason, stdoutTail: "", stderrTail: "")
    }
}

/// Parks `gate` until `release` is fulfilled, after signalling `started` — so a test can pump the
/// relay while a run genuinely holds the checkout. `gate` runs off the main actor, so it parks
/// with a plain `XCTWaiter` rather than an async continuation crossing actors.
private final class BlockingVerifier: TaskVerifier, @unchecked Sendable {
    private let started: XCTestExpectation
    private let release: XCTestExpectation

    init(started: XCTestExpectation, release: XCTestExpectation) {
        self.started = started
        self.release = release
    }

    func gate(_ verification: Verification, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt {
        guard await progress.mayStart() == .start else { return .stopped }
        started.fulfill()
        _ = await XCTWaiter.fulfillment(of: [release], timeout: 10)
        return .finished(.fixture(passed: true, exit: 1))
    }

    func verify(_ verification: Verification, sha: String, in workspace: URL, progress: VerificationProgress) async -> VerificationAttempt {
        guard await progress.mayStart() == .start else { return .stopped }
        return .finished(.fixture(passed: true, exit: 0))
    }
}

/// Test-only: ages a queued message without a production setter. Rebuilds through `PendingMessage.init`,
/// preserving every field.
private extension PendingMessage {
    func with(createdAt: Date) -> PendingMessage {
        PendingMessage(
            id: id, fromAgent: fromAgent, toAgent: toAgent, prompt: prompt, claimedFiles: claimedFiles, status: status,
            rerouteCount: rerouteCount, createdAt: createdAt, deliveredAt: deliveredAt, kind: kind, taskId: taskId,
            contentHash: contentHash, toSessionId: toSessionId, fromProject: fromProject, fromSessionId: fromSessionId,
            chainDepth: chainDepth
        )
    }
}

/// Test-only: ages a row without a production setter. Rebuilds through `TaskRecord.init`,
/// preserving every field.
private extension TaskRecord {
    func with(createdAt: Date) -> TaskRecord {
        TaskRecord(
            id: id, fromAgent: fromAgent, fromSessionId: fromSessionId, tier: tier, model: model, toAgent: toAgent,
            assigneeSessionId: assigneeSessionId, prompt: prompt, files: files, state: state, hop: hop,
            createdAt: createdAt, queuedAt: queuedAt, deliveredAt: deliveredAt, startedAt: startedAt, finishedAt: finishedAt,
            leaseExpiresAt: leaseExpiresAt, report: report, cancelReason: cancelReason,
            unreportedTurnEndNotified: unreportedTurnEndNotified, verification: verification, gate: gate,
            verdict: verdict, targetSessionId: targetSessionId, fromProject: fromProject, isQuestion: isQuestion
        )
    }
}
