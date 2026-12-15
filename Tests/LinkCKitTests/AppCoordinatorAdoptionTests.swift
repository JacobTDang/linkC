import XCTest
@testable import LinkCKit

/// An agent the user starts in a linkC terminal becomes a session of the coordinator, under the terminal's own
/// id, while it runs; when it ends the session goes and the terminal stays. The terminals come from a
/// `ShellCoordinator`, whose rows these tests fill directly when no process is needed.
@MainActor
final class AppCoordinatorAdoptionTests: XCTestCase {
    private var tempDir: URL!
    private var coordinators: [AppCoordinator] = []
    private var terminalManagers: [TerminalSessionManager] = []

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-adoption-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        coordinators.forEach { $0.shutdown() }
        for manager in terminalManagers { for session in manager.sessions { manager.terminate(session.id) } }
        coordinators = []
        terminalManagers = []
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    private final class RecordingSink: NotificationSink, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(id: String, title: String, body: String)] = []
        var deliveries: [(id: String, title: String, body: String)] {
            lock.lock(); defer { lock.unlock() }; return items
        }
        func deliver(id: String, title: String, body: String) {
            lock.lock(); items.append((id, title, body)); lock.unlock()
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date()
        func advance(_ seconds: TimeInterval) { lock.lock(); date = date.addingTimeInterval(seconds); lock.unlock() }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    }

    /// One coordinator and the shell coordinator it adopts from, sharing a terminal manager.
    private struct World {
        let coordinator: AppCoordinator
        let shells: ShellCoordinator
        let sink: RecordingSink
        /// The canonical folder the shells run in.
        let folder: String
        let shellManifestDir: URL
        let settingsDir: URL
    }

    private func makeWorld(
        watching: @escaping @MainActor @Sendable (String) -> Bool = { _ in false },
        shellPath: String = "/bin/cat",
        claudeSessions: URL? = nil,
        knownProjectsFile: KnownProjectsFile? = nil,
        remoteControlRequests: OpenRequestStore? = nil,
        now: @escaping @MainActor @Sendable () -> Date = Date.init
    ) throws -> World {
        let terminals = TerminalSessionManager()
        terminalManagers.append(terminals)
        let sink = RecordingSink()
        let settingsDir = tempDir.appendingPathComponent("settings")
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let folder = tempDir.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let coordinator = AppCoordinator(
            terminals: terminals,
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: "/bin/sh",
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            modelSettings: { .seeded },
            modelLists: TestModelLists.none,
            deliverySettle: 0,
            now: now,
            knownProjectsFile: knownProjectsFile,
            remoteControlRequests: remoteControlRequests,
            isWatching: watching
        )
        coordinators.append(coordinator)
        let shellManifestDir = tempDir.appendingPathComponent("shells")
        let shells = ShellCoordinator(
            terminals: terminals, manifestDir: shellManifestDir, shellPath: { shellPath },
            claudeActivity: ClaudeActivityReader(
                directory: claudeSessions ?? tempDir.appendingPathComponent("no-claude-sessions")))
        coordinator.shells = shells
        return World(coordinator: coordinator, shells: shells, sink: sink, folder: ProjectPath.canonical(folder.path),
                     shellManifestDir: shellManifestDir, settingsDir: settingsDir)
    }

    /// A terminal row with no process behind it, as sampling would leave it with `agent` running in it.
    @discardableResult
    private func row(
        _ world: World, id: String = "T1", agent: AgentKind?, activity: TerminalAgentActivity? = nil
    ) -> ShellRow {
        if world.shells.store.row(id: id) == nil { world.shells.store.add(id: id, cwd: world.folder, title: "work") }
        world.shells.store.updateDetectedAgent(id: id, agent: agent, activity: activity)
        return world.shells.store.row(id: id)!
    }

    /// A program to stand in for the user's shell: it turns bracketed paste on, as an interactive shell does,
    /// and then only echoes what it is typed.
    private func pasteEnabledShell() throws -> String {
        let script = tempDir.appendingPathComponent("paste-shell")
        try "#!/bin/sh\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    /// What a terminal's process tree shows: `agent` runs in it, or nothing does.
    private func processTree(showing agent: AgentKind?, holdingTheTerminal: Bool = true) -> AgentProbe {
        AgentProbe(inTree: { _ in agent }, atOrUnder: { _ in agent }, foregroundGroup: { _ in nil }, now: Date.init,
                   agentHoldsTerminal: { _, kind in agent == kind && holdingTheTerminal })
    }

    private struct InjectedFailure: Error {}

    /// An idle `agent` adopted in a real terminal that has turned paste on, as a shell does, with the agent
    /// running in it.
    private func adoptedAgent(
        _ world: World, _ agent: AgentKind
    ) async throws -> (id: String, terminal: TerminalSession) {
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))
        terminal.agentProbe = processTree(showing: agent)
        terminal.terminalView.getTerminal().resize(cols: 120, rows: 40)
        var negotiated = false
        for _ in 0..<TestWait.polls where !negotiated {
            negotiated = terminal.acceptsPaste
            if !negotiated { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(negotiated, "the terminal never turned paste on")
        row(world, id: shell.id, agent: agent)
        world.coordinator.reconcileAdoptedTerminals()
        world.coordinator.store.updateState(id: shell.id, to: .ready)
        return (shell.id, terminal)
    }

    /// The agent has exited back to the shell, and the row has shown no agent for one tick: the session still
    /// stands, idle, as it does for the ticks before its drop.
    private func agentExits(_ world: World, id: String, terminal: TerminalSession) {
        terminal.agentProbe = processTree(showing: nil)
        row(world, id: id, agent: nil)
        world.coordinator.reconcileAdoptedTerminals()
    }

    private func activity(_ state: TerminalAgentActivity.State) -> TerminalAgentActivity {
        TerminalAgentActivity(state: state, waitingFor: state == .waiting ? "dialog open" : nil, since: Date())
    }

    // MARK: - Adopting, retyping and dropping

    func testAnAgentRunningInATerminalBecomesASessionUnderTheTerminalsId() throws {
        let world = try makeWorld()
        row(world, agent: .codex)

        world.coordinator.reconcileAdoptedTerminals()

        let session = try XCTUnwrap(world.coordinator.store.session(id: "T1"))
        XCTAssertTrue(session.adoptedTerminal)
        XCTAssertEqual(session.agentKind, .codex)
        XCTAssertEqual(session.cwd, world.folder)
        XCTAssertEqual(session.title, "work")
        XCTAssertEqual(session.state, .starting)
        XCTAssertNil(session.model)
        XCTAssertNil(session.modelTier)
        XCTAssertNil(world.coordinator.terminals.session(id: "T1"), "adopting starts no terminal")
        XCTAssertTrue(world.coordinator.manifest.entries.isEmpty, "an adopted session is never remembered")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: world.settingsDir.appendingPathComponent("session-T1.json").path), "and gets no settings file")
    }

    /// The relay compares a session's folder with the canonical workspace, so a terminal opened through a
    /// symlink (`/tmp`, a linked project folder) is adopted under the folder it resolves to.
    func testTheSessionTakesTheCanonicalFolderOfItsTerminal() throws {
        let world = try makeWorld()
        let linked = tempDir.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: world.folder)
        world.shells.store.add(id: "T1", cwd: linked.path, title: "linked")
        world.shells.store.updateDetectedAgent(id: "T1", agent: .codex)

        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertNotEqual(linked.path, world.folder)
        XCTAssertEqual(world.coordinator.store.session(id: "T1")?.cwd, world.folder)
    }

    func testAPlainTerminalAndATerminalRunningTheShellAreNotAdopted() throws {
        let world = try makeWorld()
        row(world, id: "PLAIN", agent: nil)
        row(world, id: "SHELL", agent: .shell)

        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertTrue(world.coordinator.store.sessions.isEmpty)
    }

    func testTheTerminalsAgentChangingRetypesItsSession() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        row(world, agent: .agy)
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertEqual(world.coordinator.store.session(id: "T1")?.agentKind, .agy)
        XCTAssertEqual(world.coordinator.store.sessions.count, 1)
    }

    /// The new agent is not the old one: it takes none of its state, model or conversation, as a session adopted for
    /// the first time has none.
    func testARetypedSessionStartsAsAFreshlyAdoptedOneDoes() throws {
        let world = try makeWorld()
        let store = world.coordinator.store
        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        store.updateState(id: "T1", to: .waitingPermission)
        store.updateModel(id: "T1", model: "opus", modelTier: .deep)
        let fresh = try XCTUnwrap(store.session(id: "T1"))

        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        let retyped = try XCTUnwrap(store.session(id: "T1"))
        XCTAssertEqual(retyped.agentKind, .codex)
        XCTAssertEqual(retyped.state, .starting, "not the old agent's waiting-for-permission")
        XCTAssertNil(retyped.model)
        XCTAssertNil(retyped.modelTier)
        XCTAssertNil(retyped.claudeSessionId)
        XCTAssertEqual(retyped.title, fresh.title)
        XCTAssertTrue(retyped.adoptedTerminal)
        XCTAssertEqual(retyped.cwd, fresh.cwd)
    }

    /// One sample that misses the agent must not end its session, and a message to the session's id in that
    /// window must not fail as "worker ended": the session goes after two ticks in a row with no agent.
    func testASessionGoesOnlyAfterTwoTicksWithNoAgent() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        row(world, agent: nil)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNotNil(world.coordinator.store.session(id: "T1"), "one miss keeps it")

        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        row(world, agent: nil)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNotNil(world.coordinator.store.session(id: "T1"), "the agent seen again starts the count over")

        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNil(world.coordinator.store.session(id: "T1"), "two misses in a row drop it")
    }

    func testATerminalThatExitedDropsItsSessionAtOnce() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        world.shells.store.markExited(id: "T1", code: 0)
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertNil(world.coordinator.store.session(id: "T1"))
    }

    func testATerminalThatIsGoneDropsItsSessionAtOnce() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        world.shells.store.remove(id: "T1")
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertNil(world.coordinator.store.session(id: "T1"))
    }

    /// The shell's exit ends the session before the row reads as exited, so nothing in between sees a live
    /// session on a dead terminal.
    func testAShellExitingEndsItsSessionFirst() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        var rowStateWhenTold: ShellState?
        let ending = world.shells.onExit
        world.shells.onExit = { id in
            ending?(id)
            rowStateWhenTold = world.shells.store.row(id: id)?.state
        }

        world.shells.onExit?("T1")

        XCTAssertNil(world.coordinator.store.session(id: "T1"))
        XCTAssertEqual(rowStateWhenTold, .running)
    }

    func testAShellExitingWithNoSessionChangesNothing() throws {
        let world = try makeWorld()
        _ = world.coordinator.store.create(cwd: world.folder, title: "launched", id: "L1", agentKind: .claude)

        world.shells.onExit?("L1")
        world.shells.onExit?("unknown")

        XCTAssertNotNil(world.coordinator.store.session(id: "L1"), "a launched session is not an adopted one")
    }

    /// An adopted session under a terminal's id never reaches the terminal's own removal, or its manifest entry.
    func testTheTerminalOutlivesItsSession() async throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNotNil(world.coordinator.store.session(id: shell.id))

        row(world, id: shell.id, agent: nil)
        world.coordinator.reconcileAdoptedTerminals()
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertNil(world.coordinator.store.session(id: shell.id))
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))
        XCTAssertTrue(terminal.isRunning, "the terminal is not killed")
        XCTAssertEqual(world.shells.store.row(id: shell.id)?.state, .running)
        XCTAssertNil(ShellManifest(directory: world.shellManifestDir).entries.first { $0.id == shell.id }?.endedAt,
                     "the shell's manifest entry is not stamped ended")
        XCTAssertTrue(world.coordinator.manifest.entries.isEmpty)
    }

    /// Gives the adopted session `T1` everything the coordinator keeps for a session, and returns what the
    /// test needs to see it go.
    private func keepStateForAdoptedSession(_ world: World) throws -> (tracker: UsageTracker, quiet: Date) {
        let coordinator = world.coordinator
        coordinator.recordInjection(sessionId: "T1", text: "typed by the relay")
        coordinator.limitSignatures["T1"] = "banner"
        coordinator.limitScans["T1"] = LimitScan(screen: 1, agent: .claude, injected: [], windowSpent: false)
        coordinator.limitHolds["T1"] = LimitHold(taskId: "task", since: Date())
        coordinator.limitHeldModelTasks["T1"] = "task"
        coordinator.remoteControl.lastUserInput["T1"] = Date()
        coordinator.sessionStatuses.accept(sessionId: "T1", body: Data(#"{"model":{"id":"claude-opus-5-5"}}"#.utf8))
        coordinator.store.updateState(id: "T1", to: .finished)
        coordinator.notifications.post(session: try XCTUnwrap(coordinator.store.session(id: "T1")))
        XCTAssertEqual(world.sink.deliveries.count, 1)
        // The transcript the usage tracker follows, the status file linkC watches, and a quiet stretch begun.
        let transcript = tempDir.appendingPathComponent("transcript.jsonl")
        try "{\"type\":\"ai-title\",\"aiTitle\":\"Named\"}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        tracker.bind(sessionId: "T1", transcriptPath: transcript.path)
        tracker.refreshSession("T1")
        XCTAssertEqual(tracker.sessionTitle("T1"), "Named", "the tracker follows the session")
        try coordinator.statusLines.watch(sessionId: "T1")
        let quiet = Date()
        XCTAssertFalse(coordinator.turnEndDebounce.poll(sessionId: "T1", isWorking: false, now: quiet))
        return (tracker, quiet)
    }

    private func assertNothingKept(
        _ world: World, _ kept: (tracker: UsageTracker, quiet: Date), userInputIsKept: Bool = false
    ) {
        let coordinator = world.coordinator
        XCTAssertNil(coordinator.lastInjectionAt["T1"])
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: "T1"), [])
        XCTAssertNil(coordinator.limitSignatures["T1"])
        XCTAssertNil(coordinator.limitScans["T1"])
        XCTAssertNil(coordinator.limitHolds["T1"])
        XCTAssertNil(coordinator.limitHeldModelTasks["T1"])
        XCTAssertEqual(coordinator.remoteControl.lastUserInput["T1"] != nil, userInputIsKept)
        XCTAssertNil(coordinator.screenUnchangedSince("T1"))
        XCTAssertNil(coordinator.sessionStatuses.status(for: "T1"))
        XCTAssertNil(kept.tracker.sessionTitle("T1"), "the usage tracker no longer follows it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: coordinator.statusLines.fileURL(sessionId: "T1").path),
                       "its status file is no longer watched")
        // A quiet stretch that had begun is forgotten: polling past the quiet period only begins another.
        XCTAssertFalse(coordinator.turnEndDebounce.poll(
            sessionId: "T1", isWorking: false, now: kept.quiet.addingTimeInterval(coordinator.turnEndQuietPeriod + 1)))
    }

    /// The id comes back when the next agent starts in the same terminal, so nothing of the last one may stay.
    func testDroppingASessionClearsWhatTheCoordinatorKeptForIt() throws {
        let world = try makeWorld()
        let coordinator = world.coordinator
        row(world, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        let kept = try keepStateForAdoptedSession(world)

        coordinator.unadopt(sessionId: "T1")

        XCTAssertNil(coordinator.store.session(id: "T1"))
        assertNothingKept(world, kept)
        // The notification dedupe entry is gone: the same state, at once, is told again.
        _ = coordinator.store.create(cwd: world.folder, title: "work", id: "T1", agentKind: .claude, adoptedTerminal: true)
        coordinator.store.updateState(id: "T1", to: .finished)
        coordinator.notifications.post(session: try XCTUnwrap(coordinator.store.session(id: "T1")))
        XCTAssertEqual(world.sink.deliveries.count, 2)
    }

    /// An agent swapped for another inside the two-tick window carries the old one's injections, limit holds
    /// and watches into the new one's session unless the swap clears them.
    func testAnAgentSwappedForAnotherStartsFromANewSession() throws {
        let world = try makeWorld()
        let coordinator = world.coordinator
        row(world, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        let kept = try keepStateForAdoptedSession(world)

        row(world, agent: .codex)
        coordinator.reconcileAdoptedTerminals()

        XCTAssertEqual(coordinator.store.session(id: "T1")?.agentKind, .codex, "the session carries on, retyped")
        assertNothingKept(world, kept, userInputIsKept: true)  // the user's last key belongs to the terminal
    }

    /// The state sampler reads a session's agent from its terminal too, but an adopted session's kind is the
    /// reconcile pass's to change: retyping it there is what ends what the old agent held.
    func testTheStateSamplerLeavesTheKindOfAnAdoptedSessionToTheReconcilePass() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        terminal.agentProbe = processTree(showing: .codex)
        coordinator.sampleAgentStates()

        XCTAssertEqual(coordinator.store.session(id: id)?.agentKind, .claude, "the sampler did not retype it")
        row(world, id: id, agent: .codex)
        coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(coordinator.store.session(id: id)?.agentKind, .codex)
        XCTAssertEqual(coordinator.remoteControl.runs[id]?.outcome, .failed(RemoteControl.agentChanged),
                       "the retype's cleanup ran")
    }

    /// `cleanup` and `unadopt` share one purge: a launched session's end still clears all of it.
    func testEndingALaunchedSessionStillClearsWhatTheCoordinatorKeptForIt() throws {
        let world = try makeWorld()
        let coordinator = world.coordinator
        _ = coordinator.store.create(cwd: world.folder, title: "launched", id: "L1", agentKind: .claude)
        coordinator.recordInjection(sessionId: "L1", text: "typed by the relay")
        coordinator.limitSignatures["L1"] = "banner"
        coordinator.limitHeldModelTasks["L1"] = "task"
        coordinator.remoteControl.lastUserInput["L1"] = Date()

        coordinator.cleanup(sessionId: "L1", end: .stopped)

        XCTAssertNil(coordinator.store.session(id: "L1"))
        XCTAssertNil(coordinator.lastInjectionAt["L1"])
        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: "L1"), [])
        XCTAssertNil(coordinator.limitSignatures["L1"])
        XCTAssertNil(coordinator.limitHeldModelTasks["L1"])
        XCTAssertNil(coordinator.remoteControl.lastUserInput["L1"])
    }

    // MARK: - Closing, ending and shutting down

    func testClosingAnAdoptedSessionClosesItsTerminal() async throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()

        world.coordinator.stopSession(shell.id)

        XCTAssertNil(world.coordinator.store.session(id: shell.id))
        XCTAssertNil(world.shells.store.row(id: shell.id), "the terminal's row is closed, as closing the terminal does")
        XCTAssertNil(world.coordinator.terminals.session(id: shell.id))
        XCTAssertNotNil(ShellManifest(directory: world.shellManifestDir).entries.first { $0.id == shell.id }?.endedAt,
                        "the shell's own manifest entry is stamped, as closing the terminal does")
        XCTAssertTrue(world.coordinator.manifest.entries.isEmpty)
    }

    /// The panel closes a terminal by its id whether or not an agent is adopted in it at that moment: the agent
    /// may have ended a tick ago. The terminal belongs to the shell coordinator, so it is closed through it.
    func testClosingATerminalWhoseSessionWasDroppedClosesItThroughTheShellCoordinator() async throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        row(world, id: shell.id, agent: nil)
        world.coordinator.reconcileAdoptedTerminals()
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNil(world.coordinator.store.session(id: shell.id), "the session is already gone")

        world.coordinator.stopSession(shell.id)

        XCTAssertNil(world.shells.store.row(id: shell.id), "the row is closed, as closing the terminal does")
        XCTAssertNil(world.coordinator.terminals.session(id: shell.id))
        XCTAssertNotNil(ShellManifest(directory: world.shellManifestDir).entries.first { $0.id == shell.id }?.endedAt,
                        "the shell's own manifest entry is stamped")
    }

    /// A reported end of an adopted session is not the end of its terminal: `cleanup` drops a launched
    /// session's terminal with it, and that must not happen here.
    func testAnEndedReportDoesNotRemoveTheTerminalOfAnAdoptedSession() throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()

        world.coordinator.cleanup(sessionId: shell.id, end: .reportedEnded)

        XCTAssertNil(world.coordinator.store.session(id: shell.id))
        XCTAssertNotNil(world.coordinator.terminals.session(id: shell.id))
        XCTAssertEqual(world.shells.store.row(id: shell.id)?.state, .running)
        XCTAssertTrue(world.coordinator.manifest.entries.isEmpty)
    }

    func testAnAdoptedSessionIsNeverRecordedForARestore() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        _ = world.coordinator.store.create(cwd: world.folder, title: "launched", id: "L1", agentKind: .claude)

        world.coordinator.prepareForShutdown()

        XCTAssertEqual(world.coordinator.manifest.entries.map(\.linkcId), ["L1"], "only the launched session is remembered")
        world.coordinator.restoreActiveSessions()
        XCTAssertNil(world.coordinator.terminals.session(id: "T1"), "nothing relaunches the adopted one")
    }

    // MARK: - What an adopted Claude reports

    func testAnAdoptedClaudesStateFollowsWhatItReports() throws {
        let world = try makeWorld()
        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        func state() -> SessionState? { world.coordinator.store.session(id: "T1")?.state }

        row(world, agent: .claude, activity: activity(.idle))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(state(), .ready)

        row(world, agent: .claude, activity: activity(.working))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(state(), .working)
        XCTAssertNotNil(world.coordinator.store.session(id: "T1")?.turnStartedAt)

        row(world, agent: .claude, activity: activity(.waiting))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(state(), .waitingPermission)

        row(world, agent: .claude, activity: activity(.idle))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(state(), .finished)

        row(world, agent: .claude, activity: nil)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(state(), .finished, "a Claude that reports nothing leaves the state as it was")
    }

    /// Claude keeps its status under `CLAUDE_CONFIG_DIR` when that is set, and linkC reads the default folder:
    /// a Claude that never shows up there would otherwise sit at its first state without a word said.
    func testAnAdoptedClaudeThatReportsNoStatusIsReportedOnceAfterThirtySeconds() throws {
        let clock = TestClock()
        let world = try makeWorld(now: { clock.now() })
        var lines: [String] = []
        world.coordinator.adoptionWarning = { lines.append($0) }
        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()

        clock.advance(29)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines, [], "not yet")

        clock.advance(2)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains("CLAUDE_CONFIG_DIR") == true, "\(lines)")
        XCTAssertTrue(lines.first?.contains("T1") == true, "it names the terminal: \(lines)")

        clock.advance(120)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines.count, 1, "said once")
    }

    func testAnAdoptedClaudeThatReportsStatusIsNotReported() throws {
        let clock = TestClock()
        let world = try makeWorld(now: { clock.now() })
        var lines: [String] = []
        world.coordinator.adoptionWarning = { lines.append($0) }
        row(world, agent: .claude, activity: activity(.idle))
        world.coordinator.reconcileAdoptedTerminals()

        clock.advance(120)
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertEqual(lines, [])
    }

    /// Only a Claude keeps the file, so another agent in the terminal is not waited on for it, and a Claude that
    /// replaces it starts the wait again.
    func testTheWaitForAClaudesStatusStartsWithTheClaude() throws {
        let clock = TestClock()
        let world = try makeWorld(now: { clock.now() })
        var lines: [String] = []
        world.coordinator.adoptionWarning = { lines.append($0) }
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        clock.advance(120)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines, [], "Codex has no status file")

        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        clock.advance(29)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines, [], "the wait began when Claude did")
        clock.advance(2)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(lines.count, 1)
    }

    func testAnAdoptedClaudeWaitingOrFinishedNotifiesWhenTheUserIsNotWatching() throws {
        let world = try makeWorld()
        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()

        row(world, agent: .claude, activity: activity(.working))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertTrue(world.sink.deliveries.isEmpty, "working is not news")

        row(world, agent: .claude, activity: activity(.waiting))
        world.coordinator.reconcileAdoptedTerminals()
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(world.sink.deliveries.map(\.body), ["work · needs permission"], "told once, on entering the state")

        row(world, agent: .claude, activity: activity(.idle))
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(world.sink.deliveries.map(\.body), ["work · needs permission", "work · finished"])
    }

    func testAnAdoptedClaudeStaysQuietWhileTheUserWatchesItsTerminal() throws {
        let world = try makeWorld(watching: { $0 == "T1" })
        row(world, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()

        row(world, agent: .claude, activity: activity(.waiting))
        world.coordinator.reconcileAdoptedTerminals()
        row(world, agent: .claude, activity: activity(.idle))
        world.coordinator.reconcileAdoptedTerminals()

        XCTAssertEqual(world.coordinator.store.session(id: "T1")?.state, .finished)
        XCTAssertTrue(world.sink.deliveries.isEmpty)
    }

    // MARK: - Rules for sessions that are not launched

    /// `linkc_switch_model` with no session id switches the first live session of the agent in the folder:
    /// never the terminal a user is typing into, unless that one is named.
    func testSwitchingAModelNeverFallsBackToAnAdoptedSession() throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        try XCTUnwrap(world.coordinator.terminals.session(id: shell.id)).agentProbe = processTree(showing: .claude)

        XCTAssertThrowsError(try world.coordinator.switchModel(in: world.folder, agent: .claude, to: "haiku")) { error in
            guard case LinkCError.process(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("No active session found"), message)
        }
        let named = try world.coordinator.switchModel(in: world.folder, agent: .claude, to: "haiku", sessionId: shell.id)
        XCTAssertTrue(named.contains("in session \(shell.id)."), named)

        _ = world.coordinator.store.create(cwd: world.folder, title: "launched", id: "L1", agentKind: .claude)
        let fallback = try world.coordinator.switchModel(in: world.folder, agent: .claude, to: "haiku")
        XCTAssertTrue(fallback.contains("in session L1."), fallback)
    }

    /// A restore is refused while another session holds the conversation, and an adopted one holds it too: a
    /// real agent runs there. Pinned so it is a decision, not an accident.
    func testAnAdoptedSessionBlocksARestoreOfTheSameKindInItsFolder() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        let card = RestorableSession(linkcId: "OLD", cwd: world.folder, title: "earlier", agentKind: .codex)

        XCTAssertThrowsError(try world.coordinator.restore(card)) { error in
            XCTAssertTrue(String(describing: error).contains("already open"), "\(error)")
        }
    }

    /// The cadence and the delivery choose a target the same way: a message nobody addressed has none among
    /// adopted sessions, so it does not hold the fast cadence; one addressed to the id has one.
    func testTheCadenceAndTheDeliveryAgreeAboutAnAdoptedTarget() throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        row(world, id: shell.id, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        let inbox = InboxStore(workspaceRoot: world.folder)
        let unaddressed = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "anyone?")

        world.coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertNil(try world.coordinator.deliveryTarget(for: unaddressed, in: world.folder, inboxStore: inbox, caller: "test"))
        XCTAssertTrue(world.coordinator.relayWork.isEmpty, "nothing could take it, so it holds no fast cadence")

        let addressed = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: shell.id, body: "you")
        world.coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertEqual(try world.coordinator.deliveryTarget(for: addressed, in: world.folder, inboxStore: inbox, caller: "test")?.id,
                       shell.id)
        XCTAssertFalse(world.coordinator.relayWork.isEmpty, "a message to its id has a live target")
    }

    /// A shell turned paste on long before the agent started in it, so the settle margin that protects an
    /// agent still starting up has to count from the agent, not from the shell.
    func testAnAgentAdoptedOrSwappedGetsAFreshPasteSettle() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))
        var negotiated = false
        for _ in 0..<TestWait.polls where !negotiated {
            negotiated = terminal.acceptsPaste
            if !negotiated { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertNotNil(terminal.pasteReadySince, "the shell turned paste on before any agent ran")

        row(world, id: shell.id, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNil(terminal.pasteReadySince, "the settle counts again from the adoption")

        XCTAssertTrue(terminal.acceptsPaste)
        XCTAssertNotNil(terminal.pasteReadySince)
        row(world, id: shell.id, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        XCTAssertNil(terminal.pasteReadySince, "and again from the swap")
    }

    // MARK: - Typing into a terminal whose agent ended

    /// The session outlives its agent by up to two ticks, idle, and a shell has bracketed paste on: whatever
    /// linkC typed then would be pasted and run as a command. Every way in looks at the terminal itself first.
    func testARelayedMessageIsNotTypedAtAShellAfterItsAgentEnded() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        agentExits(world, id: id, terminal: terminal)
        XCTAssertNotNil(coordinator.store.session(id: id), "one quiet tick does not drop it yet")
        let inbox = InboxStore(workspaceRoot: world.folder)
        let message = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "rm -rf nothing")

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id], "the message stays queued")

        // The agent runs again: the same message goes in.
        terminal.agentProbe = processTree(showing: .codex)
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
        XCTAssertEqual(try inbox.fetchPending().count, 0)
    }

    /// An adopted terminal is the user's own: a message is not typed into it within moments of their last key, as
    /// Remote Control is not, and it stays queued until they stop.
    func testARelayedMessageWaitsForTheUserToStopTypingInAnAdoptedTerminal() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let message = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "when you can")
        terminal.onUserInput?()
        XCTAssertNotNil(coordinator.remoteControl.lastUserInput[id], "the key was noted")

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing is typed within moments of the user's key")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id], "the message stays queued")

        coordinator.remoteControl.lastUserInput[id] = Date().addingTimeInterval(-RemoteControl.userQuiet - 1)
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
        XCTAssertEqual(try inbox.fetchPending().count, 0)
    }

    func testATaskWaitsForTheUserToStopTypingInAnAdoptedTerminal() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: id, prompt: "carry on", files: [])
        terminal.onUserInput?()

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing is typed within moments of the user's key")
        XCTAssertNil(try inbox.task(id: task.id)?.assigneeSessionId, "the task was not marked delivered")

        coordinator.remoteControl.lastUserInput[id] = Date().addingTimeInterval(-RemoteControl.userQuiet - 1)
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertEqual(try inbox.task(id: task.id)?.assigneeSessionId, id)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
    }

    /// A silent turn's nudge is typed the way a task is: not while the user is at the adopted terminal. Nothing would
    /// try it again, so the delegator is told now, with why there was no nudge.
    func testANudgeHeldByTheUserAtAnAdoptedTerminalTellsTheDelegatorInstead() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: id, prompt: "carry on", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: id)
        try inbox.markTaskStarted(taskId: task.id)
        coordinator.store.updateState(id: id, to: .finished)
        terminal.onUserInput?()

        XCTAssertEqual(coordinator.relayTurnEnd(sessionId: id, workspacePath: world.folder), 1)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing is typed within moments of the user's key")
        let saved = try XCTUnwrap(inbox.task(id: task.id))
        XCTAssertNil(saved.unreportedTurnEndNudgedAt, "the task was not marked nudged")
        XCTAssertTrue(saved.unreportedTurnEndNotified)
        let line = try XCTUnwrap(inbox.load().messages.first { $0.taskId == task.id }).prompt
        XCTAssertTrue(line.contains("linkC did not nudge it because the user is at its terminal"), line)
        XCTAssertTrue(line.contains("since it started"), "the line carries the commit summary: \(line)")
    }

    /// Text the user has typed in the agent's prompt is not run over, however long ago their last key was: what is
    /// typed would be appended to it and sent with it.
    func testNothingIsTypedAfterADraftInAnAdoptedAgentsPrompt() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        terminal.terminalView.feed(text: try CodexScreenFixture.terminalInput("claude-remote-control-draft"))
        let inbox = InboxStore(workspaceRoot: world.folder)
        let message = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, toSessionId: id, body: "when you can")
        let task = try inbox.createTask(from: .codex, to: .claude, targetSessionId: id, prompt: "carry on", files: [])

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing is typed after the draft")
        XCTAssertEqual(try inbox.fetchPending().filter { $0.id == message.id }.count, 1, "the message stays queued")
        XCTAssertNil(try inbox.task(id: task.id)?.assigneeSessionId, "and the task is not delivered")

        // The draft is sent: the prompt is empty and both go in.
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
    }

    private final class OnMark: @unchecked Sendable {
        var action: (String) -> Void = { _ in }
    }

    /// Marking a message delivered waits on the inbox lock, and the agent can exit in that wait: the next message of
    /// the batch is looked at again before it is marked, and stays queued when nothing runs in the terminal anymore.
    func testAMessageStaysQueuedWhenTheAgentExitsWhileAnEarlierOneIsMarked() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let first = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "first")
        let second = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "second")
        let hook = OnMark()
        hook.action = { [terminal, first, processTree = processTree(showing: nil)] markedId in
            if markedId == first.id { MainActor.assumeIsolated { terminal.agentProbe = processTree } }
        }
        let store = InboxStore(workspaceRoot: world.folder, failureInjector: { hook.action($0); return nil })

        coordinator.dispatchMessages(workspacePath: world.folder, inboxStore: store)

        XCTAssertEqual(try inbox.fetchPending().map(\.id), [second.id], "the second was not marked delivered")
    }

    /// Ctrl-Z stops the agent and gives the terminal back to the shell, though the agent's process stays in the
    /// tree: what is typed then is pasted at the shell and run as a command.
    func testNothingIsTypedAtAShellWhoseAgentIsStopped() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        terminal.agentProbe = processTree(showing: .codex, holdingTheTerminal: false)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let message = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "rm -rf nothing")

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed")
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [message.id], "the message stays queued")

        // The agent comes back to the foreground: the same message goes in.
        terminal.agentProbe = processTree(showing: .codex)
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
        XCTAssertEqual(try inbox.fetchPending().count, 0)
    }

    /// The same, with a real shell and a real Ctrl-Z, which is what the user does.
    func testAnAgentStoppedWithCtrlZDoesNotHoldItsTerminalUntilItIsResumed() async throws {
        let bin = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let program = bin.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: program.path, withDestinationPath: "/bin/sleep")
        let world = try makeWorld(shellPath: "/bin/sh")
        let coordinator = world.coordinator
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: shell.id))
        coordinator.terminals.sendInput(sessionId: shell.id, text: "'\(program.path)' 600")
        var running = false
        for _ in 0..<TestWait.polls where !running {
            running = ProcessSnooper.childPids(of: terminal.processId).contains { ProcessSnooper.detectAgent(ofProcess: $0) == .claude }
            if !running { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(running, "the program never started")
        row(world, id: shell.id, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        let session = try XCTUnwrap(coordinator.store.session(id: shell.id))
        func waitUntil(holds expected: Bool) async throws -> Bool {
            for _ in 0..<TestWait.polls {
                if coordinator.agentRunsInTerminal(session, purpose: "test") == expected { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        let held = try await waitUntil(holds: true)
        XCTAssertTrue(held, "a running agent holds its terminal")

        XCTAssertTrue(terminal.sendKeys(["\u{1A}"]))
        let stopped = try await waitUntil(holds: false)
        XCTAssertTrue(stopped, "a stopped agent does not")

        coordinator.terminals.sendInput(sessionId: shell.id, text: "fg")
        let resumed = try await waitUntil(holds: true)
        XCTAssertTrue(resumed, "and does again once the shell has put it back")
    }

    func testATaskIsNotTypedAtAShellAfterItsAgentEnded() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        agentExits(world, id: id, terminal: terminal)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let task = try inbox.createTask(from: .claude, to: .codex, targetSessionId: id, prompt: "carry", files: [])

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed")
        XCTAssertNil(try inbox.task(id: task.id)?.assigneeSessionId, "the task was not marked delivered")

        terminal.agentProbe = processTree(showing: .codex)
        coordinator.processPendingMessages(workspacePath: world.folder)
        XCTAssertEqual(try inbox.task(id: task.id)?.assigneeSessionId, id)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
    }

    /// A real `/bin/sh` terminal of `world`, with `claude` linked to `target` in a folder of programs, typed `command`
    /// (which names the link), waited on until it runs and the session is adopted. For the tests of who holds the
    /// terminal, which only a real process tree and a real terminal can answer.
    private func realClaude(_ world: World, running target: String, _ command: (_ link: String) -> String) async throws
        -> (session: Session, terminal: TerminalSession, link: String)
    {
        let bin = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("claude").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))
        world.coordinator.terminals.sendInput(sessionId: shell.id, text: command(link))
        let started = try await eventually { !self.claudePids(in: terminal).isEmpty }
        XCTAssertTrue(started, "the program never started")
        row(world, id: shell.id, agent: .claude)
        world.coordinator.reconcileAdoptedTerminals()
        return (try XCTUnwrap(world.coordinator.store.session(id: shell.id)), terminal, link)
    }

    private func claudePids(in terminal: TerminalSession) -> [pid_t] {
        ProcessSnooper.childPids(of: terminal.processId).filter { ProcessSnooper.detectAgent(ofProcess: $0) == .claude }
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<TestWait.polls {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// An agent may run its work as a child in a group of its own, which then owns the terminal: the agent holds it
    /// through that child. Here the "agent" is a shell that runs `sleep` as a job and brings it to the foreground.
    func testAnAgentHoldsItsTerminalThroughAChildThatOwnsTheForeground() async throws {
        let world = try makeWorld(shellPath: "/bin/sh")
        let (session, terminal, _) = try await realClaude(world, running: "/bin/bash") {
            "'\($0)' -c 'set -m; sleep 600 & fg'"
        }
        let agent = try XCTUnwrap(claudePids(in: terminal).first)
        let moved = try await eventually {
            ProcessSnooper.terminalForegroundGroup(of: terminal.processId).map { $0 != getpgid(agent) } ?? false
        }
        XCTAssertTrue(moved, "the child never took the foreground")

        XCTAssertTrue(world.coordinator.agentRunsInTerminal(session, purpose: "test"),
                      "the foreground is a group of the agent's own child")
    }

    /// Several agents in one terminal, one stopped and one in the foreground: the one that holds it counts, whichever
    /// the process list names first.
    func testAnAgentThatHoldsTheTerminalCountsWhenAnotherOfItsKindIsStopped() async throws {
        let world = try makeWorld(shellPath: "/bin/sh")
        let (session, terminal, link) = try await realClaude(world, running: "/bin/sleep") { "'\($0)' 600" }
        XCTAssertTrue(terminal.sendKeys(["\u{1A}"]))
        let stopped = try await eventually { !world.coordinator.agentRunsInTerminal(session, purpose: "test") }
        XCTAssertTrue(stopped, "the first one is stopped")

        world.coordinator.terminals.sendInput(sessionId: session.id, text: "'\(link)' 601")
        let second = try await eventually { self.claudePids(in: terminal).count == 2 }
        XCTAssertTrue(second, "the second never started")
        let foreground = try await eventually {
            ProcessSnooper.terminalForegroundGroup(of: terminal.processId) == self.claudePids(in: terminal).map { getpgid($0) }.max()
        }
        XCTAssertTrue(foreground, "the second never took the terminal")
        XCTAssertTrue(world.coordinator.agentRunsInTerminal(session, purpose: "test"), "the newer one holds it")

        // And the other way round, so the order the process list names them in decides nothing: the first is back.
        XCTAssertTrue(terminal.sendKeys(["\u{1A}"]))
        let bothStopped = try await eventually { !world.coordinator.agentRunsInTerminal(session, purpose: "test") }
        XCTAssertTrue(bothStopped, "neither holds it")
        world.coordinator.terminals.sendInput(sessionId: session.id, text: "fg %1")
        let firstBack = try await eventually {
            ProcessSnooper.terminalForegroundGroup(of: terminal.processId) == self.claudePids(in: terminal).map { getpgid($0) }.min()
        }
        XCTAssertTrue(firstBack, "the first never came back")
        XCTAssertTrue(world.coordinator.agentRunsInTerminal(session, purpose: "test"), "the older one holds it")
    }

    /// What the agent delegated is marked orphaned before anything is changed, so a store call that fails halfway
    /// cannot leave its delegations to the next agent started in that terminal.
    func testTheDelegationsOfAnEndedAgentAreOrphanedEvenWhenFailingItsWorkFailsHalfway() throws {
        let world = try makeWorld()
        row(world, agent: .codex)
        world.coordinator.reconcileAdoptedTerminals()
        let session = try XCTUnwrap(world.coordinator.store.session(id: "T1"))
        let inbox = InboxStore(workspaceRoot: world.folder)
        let delegated = try inbox.createTask(from: .codex, to: .claude, fromSessionId: "T1", prompt: "carry on", files: [])
        let pinned = try inbox.createTask(from: .claude, to: .codex, targetSessionId: "T1", prompt: "for the codex", files: [])
        let failing = InboxStore(workspaceRoot: world.folder, failureInjector: { $0 == pinned.id ? InjectedFailure() : nil })

        world.coordinator.failWorkBound(toTheAgentOf: session, in: failing)

        XCTAssertEqual(world.coordinator.orphanedDelegations[world.folder], [delegated.id])
        XCTAssertEqual(try inbox.task(id: pinned.id)?.state, .queued, "the call that failed changed nothing")
    }

    func testRemoteControlIsNotTypedAtAShellAfterItsAgentEnded() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        agentExits(world, id: id, terminal: terminal)
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        coordinator.handleRemoteControl()

        XCTAssertNil(coordinator.lastInjectionAt[id], "/remote-control was not typed")
        XCTAssertFalse(coordinator.remoteControl.holds(id))

        terminal.agentProbe = processTree(showing: .claude)
        coordinator.handleRemoteControl()
        XCTAssertNotNil(coordinator.lastInjectionAt[id], "with the agent running the run types its command")
        XCTAssertTrue(coordinator.remoteControl.holds(id))
    }

    /// A Remote Control run is for a Claude Code session. When the agent in the terminal changes mid-run, the run
    /// fails, and says so, before its command can reach the other agent.
    func testARemoteControlRunFailsLoudlyWhenTheAgentInTheTerminalIsRetyped() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        terminal.agentProbe = processTree(showing: .codex)
        row(world, id: id, agent: .codex)
        coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(coordinator.remoteControl.runs[id]?.outcome, .failed(RemoteControl.agentChanged), "the swap ends the run")
        coordinator.handleRemoteControl()

        XCTAssertNil(coordinator.lastInjectionAt[id], "/remote-control was not typed at the other agent")
        let notice = try XCTUnwrap(world.sink.deliveries.first, "the user is told the run failed")
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertTrue(notice.body.contains("changed"), notice.body)
    }

    /// Whatever moved a run onto a session that is not Claude Code, its command is not typed.
    func testARemoteControlRunIsNotAdvancedForASessionThatIsNotClaudeCode() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        coordinator.handleRemoteControl()

        XCTAssertNil(coordinator.lastInjectionAt[id])
        let notice = try XCTUnwrap(world.sink.deliveries.first, "the user is told the run failed")
        XCTAssertTrue(notice.body.contains(RemoteControl.agentChanged), notice.body)
        XCTAssertEqual(world.sink.deliveries.count, 1)
    }

    /// A run unfinished when its agent leaves the terminal ends there, loudly: the session's id comes back when
    /// the next agent starts in the same terminal, and the old command must not be typed into that one.
    func testARemoteControlRunEndsWhenItsAgentLeavesTheTerminal() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        agentExits(world, id: id, terminal: terminal)
        coordinator.reconcileAdoptedTerminals()
        XCTAssertNil(coordinator.store.session(id: id), "its session is gone")

        XCTAssertEqual(coordinator.remoteControl.runs[id]?.outcome, .failed(RemoteControl.agentExited))
        let notice = try XCTUnwrap(world.sink.deliveries.first, "the user is told the run failed")
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertTrue(notice.body.contains(RemoteControl.agentExited), notice.body)

        // Another Claude starts in the terminal under the same id: nothing is typed for the old run.
        terminal.agentProbe = processTree(showing: .claude)
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        row(world, id: id, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        coordinator.store.updateState(id: id, to: .ready)
        coordinator.handleRemoteControl()
        XCTAssertNil(coordinator.lastInjectionAt[id], "/remote-control was not typed at the new agent")
    }

    /// The keys that answer Remote Control's dialog are typed input too: an arrow and Enter at a shell rerun
    /// its last command.
    func testRemoteControlsKeysAreNotPressedAtAShellAfterItsAgentEnded() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        // The command was typed and its panel is up; the agent then ends with the panel still on screen.
        terminal.terminalView.feed(text: try CodexScreenFixture.terminalInput("claude-remote-control-status-panel"))
        var run = RemoteControlRun(name: "work", startedAt: Date().addingTimeInterval(-10), baseline: .nothing)
        _ = run.advance(reading: .nothing, isReadyToType: true, now: Date().addingTimeInterval(-10))
        coordinator.remoteControl.runs[id] = run
        agentExits(world, id: id, terminal: terminal)

        coordinator.handleRemoteControl()

        // The run ended with a notice that says why, and no key was pressed.
        let notice = try XCTUnwrap(world.sink.deliveries.first, "the user is told the run failed")
        XCTAssertEqual(notice.title, "linkC: Remote Control did not turn on")
        XCTAssertTrue(notice.body.contains("the agent in that terminal ended"), notice.body)
    }

    /// Remote Control keeps off a terminal the user is typing in: their keys in an adopted session's terminal count
    /// as they do in one linkC launched.
    func testRemoteControlWaitsForTheUserToStopTypingInAnAdoptedTerminal() async throws {
        let requests = OpenRequestStore(directory: tempDir.appendingPathComponent("rc-requests"))
        let world = try makeWorld(shellPath: try pasteEnabledShell(), remoteControlRequests: requests)
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        terminal.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        coordinator.remoteControl.runs[id] = RemoteControlRun(name: "work", startedAt: Date(), baseline: .nothing)

        terminal.onUserInput?()
        XCTAssertNotNil(coordinator.remoteControl.lastUserInput[id], "the key was noted")
        coordinator.handleRemoteControl()
        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing is typed within moments of the user's key")

        // Moments later the user has stopped: it is typed.
        coordinator.remoteControl.lastUserInput[id] = Date().addingTimeInterval(-RemoteControl.userQuiet - 1)
        coordinator.handleRemoteControl()
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
    }

    /// A key in a plain terminal is nobody's business: nothing is kept for a terminal with no session.
    func testAKeyInATerminalWithNoSessionIsNotKept() throws {
        let world = try makeWorld()
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))

        terminal.onUserInput?()

        XCTAssertTrue(world.coordinator.remoteControl.lastUserInput.isEmpty)
    }

    func testAnOpeningPromptIsNotTypedAtAShellAfterItsAgentEnded() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        agentExits(world, id: id, terminal: terminal)
        coordinator.openingPrompts[id] = OpeningPrompt(text: "start here", since: Date())

        coordinator.typeOpeningPrompts()

        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed")
        XCTAssertNotNil(coordinator.openingPrompts[id], "the prompt keeps waiting")

        terminal.agentProbe = processTree(showing: .codex)
        coordinator.typeOpeningPrompts()
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
        XCTAssertNil(coordinator.openingPrompts[id])
    }

    func testAModelSwitchIsNotTypedAtAShellAfterItsAgentEnded() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .claude)
        agentExits(world, id: id, terminal: terminal)

        XCTAssertThrowsError(try coordinator.switchModel(in: world.folder, agent: .claude, to: "haiku", sessionId: id)) { error in
            guard case LinkCError.process(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("no longer runs"), message)
        }
        XCTAssertNil(coordinator.lastInjectionAt[id], "nothing was typed")

        terminal.agentProbe = processTree(showing: .claude)
        _ = try coordinator.switchModel(in: world.folder, agent: .claude, to: "haiku", sessionId: id)
        XCTAssertNotNil(coordinator.lastInjectionAt[id])
    }

    /// An agent swapped for another inside the window is not the one a message was addressed to either.
    func testAMessageIsNotTypedAtAnotherAgentStartedInThePlaceOfTheAdoptedOne() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        terminal.agentProbe = processTree(showing: .claude)
        let inbox = InboxStore(workspaceRoot: world.folder)
        _ = try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "for codex")

        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertNil(coordinator.lastInjectionAt[id])
        XCTAssertEqual(try inbox.fetchPending().count, 1)
    }

    // MARK: - Work bound to the agent that ended

    /// The terminal's id is the session's, and the next agent started in the terminal has it too: whatever was
    /// addressed to the old one through the id must not reach the new one.
    private struct BoundWork {
        let toIt: PendingMessage
        let aboutItsTask: PendingMessage
        let toAnother: PendingMessage
        let notice: PendingMessage
        let pinned: TaskRecord
        let held: TaskRecord
        let delegated: TaskRecord
    }

    private func boundWork(_ inbox: InboxStore, to id: String) throws -> BoundWork {
        let delegated = try inbox.createTask(
            from: .codex, to: .claude, fromSessionId: id, targetSessionId: "ELSEWHERE", prompt: "delegated by it", files: [])
        let held = try inbox.createTask(from: .claude, to: .codex, prompt: "held by it", files: [])
        try inbox.markTaskDelivered(taskId: held.id, sessionId: id)
        return BoundWork(
            toIt: try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: id, body: "to it"),
            aboutItsTask: try inbox.enqueue(from: .claude, to: .codex, kind: .completion, taskId: delegated.id, body: "done"),
            toAnother: try inbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: "ELSEWHERE", body: "not to it"),
            notice: try inbox.enqueue(from: .claude, to: .codex, kind: .notice, toSessionId: id, body: "heads up"),
            pinned: try inbox.createTask(from: .claude, to: .codex, targetSessionId: id, prompt: "pinned to it", files: []),
            held: held,
            delegated: delegated)
    }

    private func assertBoundWorkFailed(_ world: World, _ inbox: InboxStore, _ work: BoundWork) throws {
        let pending = try inbox.fetchPending()
        XCTAssertFalse(pending.contains { $0.id == work.toIt.id }, "a message to the old agent failed")
        XCTAssertFalse(pending.contains { $0.id == work.aboutItsTask.id }, "so did one about a task it delegated")
        XCTAssertTrue(pending.contains { $0.id == work.toAnother.id }, "one for another session is left alone")
        XCTAssertTrue(pending.contains { $0.id == work.notice.id }, "and so is a notice, which is never typed")
        XCTAssertEqual(try inbox.task(id: work.pinned.id)?.state, .expired, "a task pinned to it")
        XCTAssertEqual(try inbox.task(id: work.held.id)?.state, .failed, "a task it held")
        XCTAssertEqual(try inbox.task(id: work.delegated.id)?.state, .queued, "a task it delegated carries on")
        let told = world.sink.deliveries.filter { $0.title == "linkC: a message was not delivered" }
        XCTAssertEqual(told.count, 2, "the user is told of each message")
        XCTAssertTrue(told.allSatisfy { $0.body.contains("the agent in that terminal ended") }, "\(told)")
    }

    func testWorkAddressedToAnAgentThatEndedFailsInsteadOfReachingTheNextAgentInItsTerminal() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let work = try boundWork(inbox, to: id)

        // The agent ends, and another starts in the same terminal.
        coordinator.unadopt(sessionId: id)
        try assertBoundWorkFailed(world, inbox, work)
        terminal.agentProbe = processTree(showing: .claude)
        row(world, id: id, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        coordinator.store.updateState(id: id, to: .ready)
        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: id), [], "nothing was typed into the new agent")
    }

    func testWorkAddressedToAnAgentSwappedForAnotherFailsInsteadOfReachingTheNewOne() async throws {
        let world = try makeWorld(shellPath: try pasteEnabledShell())
        let coordinator = world.coordinator
        let (id, terminal) = try await adoptedAgent(world, .codex)
        let inbox = InboxStore(workspaceRoot: world.folder)
        let work = try boundWork(inbox, to: id)

        terminal.agentProbe = processTree(showing: .claude)
        row(world, id: id, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(coordinator.store.session(id: id)?.agentKind, .claude)
        try assertBoundWorkFailed(world, inbox, work)
        coordinator.store.updateState(id: id, to: .ready)
        coordinator.processPendingMessages(workspacePath: world.folder)

        XCTAssertEqual(coordinator.recentlyInjectedTexts(sessionId: id), [], "nothing was typed into the new agent")
    }

    // MARK: - The agent's own presence on the board

    /// Starts `kind`'s program (a link to `sleep`, found by the name it was started by) in `shell` and waits for
    /// its process.
    private func startProgram(_ kind: AgentKind, in shell: TerminalSession) async throws -> pid_t {
        let bin = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let program = bin.appendingPathComponent(kind.rawValue)
        if !FileManager.default.fileExists(atPath: program.path) {
            try FileManager.default.createSymbolicLink(atPath: program.path, withDestinationPath: "/bin/sleep")
        }
        _ = shell.sendInput("'\(program.path)' 600")
        var found: pid_t?
        for _ in 0..<TestWait.polls where found == nil {
            found = ProcessSnooper.childPids(of: shell.processId).first { ProcessSnooper.detectAgent(ofProcess: $0) == kind }
            if found == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        return try XCTUnwrap(found, "\(kind.rawValue) never started")
    }

    private func tick(_ coordinator: AppCoordinator, until done: () -> Bool) async throws {
        var ticks = 0
        while !done(), ticks < 200 {
            await coordinator.runSweepTickForTests()
            ticks += 1
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The board lists agents by process: the agent's, not the shell's, which outlives it and would keep the
    /// first agent's kind through a swap. An agent that ends or is swapped is taken off the board.
    func testTheBoardNamesTheAgentsProcessAndForgetsItWhenItEnds() async throws {
        let world = try makeWorld(shellPath: "/bin/sh")
        let coordinator = world.coordinator
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: shell.id))
        let board = BlackboardStore(workspaceRoot: world.folder)
        func agents() throws -> [AgentRecord] { try board.load(timeout: 1).activeAgents }

        let claude = try await startProgram(.claude, in: terminal)
        try await tick(coordinator) { coordinator.store.session(id: shell.id) != nil && (try? agents().isEmpty) == false }

        XCTAssertEqual(try agents().map(\.pid), [claude], "the agent's process, not the shell's \(terminal.processId)")
        XCTAssertEqual(try agents().map(\.agentKind), [.claude])

        // The user ends Claude and starts Codex in the same terminal.
        kill(claude, SIGKILL)
        let codex = try await startProgram(.codex, in: terminal)
        try await tick(coordinator) { (try? agents().map(\.pid)) == [codex] }

        XCTAssertEqual(coordinator.store.session(id: shell.id)?.agentKind, .codex)
        XCTAssertEqual(try agents().map(\.pid), [codex], "Claude is off the board and Codex is on it")
        XCTAssertEqual(try agents().map(\.agentKind), [.codex])

        // Codex ends: the session goes, and so does its record.
        kill(codex, SIGKILL)
        try await tick(coordinator) { coordinator.store.session(id: shell.id) == nil }
        XCTAssertNil(coordinator.store.session(id: shell.id))
        XCTAssertEqual(try agents().map(\.pid), [], "nothing of the agent stays on the board")
    }

    /// The two ways a session ends or changes without a tick that first finds its agent missing.
    func testAnAgentsRecordIsOffTheBoardAtOnceWhenItsSessionIsDroppedOrRetyped() async throws {
        let world = try makeWorld(shellPath: "/bin/sh")
        let coordinator = world.coordinator
        let shell = try world.shells.launch(cwd: world.folder)
        let terminal = try XCTUnwrap(coordinator.terminals.session(id: shell.id))
        let board = BlackboardStore(workspaceRoot: world.folder)
        func agents() throws -> [AgentRecord] { try board.load(timeout: 1).activeAgents }
        let claude = try await startProgram(.claude, in: terminal)
        try await tick(coordinator) { (try? agents().isEmpty) == false }
        XCTAssertEqual(try agents().map(\.pid), [claude])

        // The row reads another agent: the session is retyped, and Claude's record goes with it.
        world.shells.store.updateDetectedAgent(id: shell.id, agent: .codex)
        coordinator.reconcileAdoptedTerminals()
        XCTAssertEqual(coordinator.store.session(id: shell.id)?.agentKind, .codex)
        XCTAssertEqual(try agents().map(\.pid), [])
        XCTAssertNil(coordinator.adoptedAgentPids[shell.id])

        // The row reads Claude again, its record is back, and the shell exiting drops the session and the record.
        world.shells.store.updateDetectedAgent(id: shell.id, agent: .claude)
        coordinator.reconcileAdoptedTerminals()
        try await tick(coordinator) { (try? agents().isEmpty) == false }
        XCTAssertEqual(try agents().map(\.pid), [claude])

        coordinator.shellExited(shell.id)

        XCTAssertNil(coordinator.store.session(id: shell.id))
        XCTAssertEqual(try agents().map(\.pid), [])
        XCTAssertNil(coordinator.adoptedAgentPids[shell.id])
    }

    // MARK: - A real terminal, end to end

    /// A Claude started by hand in a terminal, driven through the sweep: a program named `claude` (a link to
    /// `sleep`, found by the path it was started by) runs under an interactive shell, and the test writes the status
    /// file Claude keeps for it.
    func testAClaudeTheUserStartsInATerminalIsASessionWhileItRuns() async throws {
        let bin = tempDir.appendingPathComponent("bin")
        let sessions = tempDir.appendingPathComponent("claude-sessions")
        let start = tempDir.appendingPathComponent("start")
        let there = tempDir.appendingPathComponent("there")
        for folder in [bin, sessions, start, there] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let program = bin.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: program.path, withDestinationPath: "/bin/sleep")
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let world = try makeWorld(shellPath: "/bin/sh", claudeSessions: sessions, knownProjectsFile: file)
        let coordinator = world.coordinator
        let shell = try world.shells.launch(cwd: start.path)
        let terminal = try XCTUnwrap(world.coordinator.terminals.session(id: shell.id))
        let folder = ProjectPath.canonical(there.path)

        // Paste is turned on as an agent's terminal turns it on, then Claude starts in another folder.
        coordinator.terminals.sendInput(
            sessionId: shell.id, text: "printf '\\033[?2004h'; cd '\(there.path)'; '\(program.path)' 600")
        var claudePid: pid_t?
        for _ in 0..<TestWait.polls where claudePid == nil {
            claudePid = ProcessSnooper.childPids(of: terminal.processId).first { ProcessSnooper.detectAgent(ofProcess: $0) == .claude }
            if claudePid == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let pid = try XCTUnwrap(claudePid, "the program never started")
        func report(_ status: String) throws {
            let body: [String: Any] = ["pid": Int(pid), "status": status, "statusUpdatedAt": 1_790_000_000_000]
            try JSONSerialization.data(withJSONObject: body).write(to: sessions.appendingPathComponent("\(pid).json"))
        }
        try report("idle")

        await coordinator.runSweepTickForTests()

        // The session stands under the terminal's id, in the folder the shell had moved to, with nothing started or written.
        let session = try XCTUnwrap(coordinator.store.session(id: shell.id))
        XCTAssertTrue(session.adoptedTerminal)
        XCTAssertEqual(session.agentKind, .claude)
        XCTAssertEqual(session.cwd, folder)
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(coordinator.manifest.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: world.settingsDir.appendingPathComponent("session-\(shell.id).json").path))
        // ...and in projects.json, in the same pass, where the MCP servers read it.
        let listed = try XCTUnwrap(file.read().first { $0.path == folder }?.sessions.first { $0.id == shell.id })
        XCTAssertEqual(listed.agent, "claude")
        XCTAssertEqual(listed.adopted, true)

        // Its state follows the status file.
        let expectations: [(String, SessionState)] = [("busy", .working), ("waiting", .waitingPermission), ("idle", .finished)]
        for (status, expected) in expectations {
            try report(status)
            await coordinator.runSweepTickForTests()
            XCTAssertEqual(coordinator.store.session(id: shell.id)?.state, expected, status)
        }
        coordinator.prepareForShutdown()
        XCTAssertTrue(coordinator.manifest.entries.isEmpty, "a quit never records it")

        // A message addressed to its id is typed into the terminal; one nobody addressed is not.
        let inbox = InboxStore(workspaceRoot: folder)
        let unaddressed = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "nobody-addressed-this")
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, toSessionId: shell.id, body: "addressed-to-the-terminal")
        // Delivery waits until a fresh look at the terminal finds the agent holding it, which a loaded machine can
        // take more than one sweep to show: sweep until the text is there.
        var reached = false
        for _ in 0..<TestWait.polls where !reached {
            await coordinator.runSweepTickForTests()
            reached = terminal.recentOutput(lines: 40).contains("addressed-to-the-terminal")
            if !reached { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(reached, "the message never reached the terminal: \(terminal.recentOutput(lines: 10))")
        XCTAssertFalse(terminal.recentOutput(lines: 40).contains("nobody-addressed-this"))
        XCTAssertEqual(try inbox.fetchPending().map(\.id), [unaddressed.id])

        // The agent ends: the session goes after two quiet ticks, and the terminal carries on.
        kill(pid, SIGKILL)
        var ticks = 0
        while coordinator.store.session(id: shell.id) != nil, ticks < 200 {
            await coordinator.runSweepTickForTests()
            ticks += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(coordinator.store.session(id: shell.id), "the session outlived its agent")
        XCTAssertTrue(terminal.isRunning)
        XCTAssertNotNil(coordinator.terminals.session(id: shell.id))
        XCTAssertEqual(world.shells.store.row(id: shell.id)?.state, .running)
        XCTAssertNil(ShellManifest(directory: world.shellManifestDir).entries.first { $0.id == shell.id }?.endedAt)
        XCTAssertTrue(coordinator.manifest.entries.isEmpty)
        XCTAssertNil(coordinator.screenUnchangedSince(shell.id), "what the sweep kept for the session is gone")
        await coordinator.runSweepTickForTests()
        XCTAssertNil(try file.read().first { $0.path == folder }?.sessions.first { $0.id == shell.id }, "and so is its listing")
    }
}
