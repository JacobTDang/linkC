import XCTest
@testable import LinkCKit

/// Integration-style tests with real (harmless) PTY children, mirroring
/// AppCoordinatorIntegrationTests: launch/select semantics, the exited-row-keeps-scrollback
/// contract, stop/dismiss/relaunch, and fail-loud launch errors.
@MainActor
final class ShellCoordinatorTests: XCTestCase {

    nonisolated(unsafe) private var terminals: TerminalSessionManager!

    override func setUp() async throws {
        terminals = TerminalSessionManager()
    }

    override func tearDown() async throws {
        for session in terminals.sessions { terminals.terminate(session.id) }
    }

    private func makeCoordinator(shell: String) -> ShellCoordinator {
        ShellCoordinator(terminals: terminals, shellPath: { shell })
    }

    /// Poll until `condition` is true or ~2s elapse — child exits arrive via the main queue.
    private func waitUntil(_ condition: @autoclosure () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition never became true")
    }

    func testLaunchRunsAndSelects() throws {
        let coordinator = makeCoordinator(shell: "/bin/cat")  // blocks forever, exits on SIGTERM
        let row = try coordinator.launch(cwd: "/tmp")

        XCTAssertEqual(coordinator.store.row(id: row.id)?.state, .running)
        XCTAssertEqual(row.title, "tmp", "title derives from the folder name")
        XCTAssertNotNil(terminals.session(id: row.id))
        XCTAssertEqual(terminals.selectedId, row.id, "a new terminal opens selected, like sessions")
    }

    func testNaturalExitKeepsRowAndScrollback() async throws {
        let coordinator = makeCoordinator(shell: "/usr/bin/true")  // exits 0 immediately
        let row = try coordinator.launch(cwd: "/tmp")

        try await waitUntil(coordinator.store.row(id: row.id)?.state == .exited(0))
        XCTAssertEqual(coordinator.store.rows.count, 1, "exited terminal stays visible")
        XCTAssertNotNil(terminals.session(id: row.id), "scrollback stays inspectable")
    }

    func testCrashExitCarriesCode() async throws {
        let coordinator = makeCoordinator(shell: "/usr/bin/false")  // exits 1
        let row = try coordinator.launch(cwd: "/tmp")
        try await waitUntil(coordinator.store.row(id: row.id)?.state == .exited(1))
    }

    func testDecodeWaitStatus() {
        XCTAssertEqual(ShellCoordinator.decodeWaitStatus(0), 0, "clean exit")
        XCTAssertEqual(ShellCoordinator.decodeWaitStatus(256), 1, "exit(1) as raw waitpid status")
        XCTAssertEqual(ShellCoordinator.decodeWaitStatus(35 << 8), 35)
        XCTAssertNil(ShellCoordinator.decodeWaitStatus(9), "SIGKILL death has no exit code")
        XCTAssertNil(ShellCoordinator.decodeWaitStatus(nil))
    }

    func testStopKillsAndRemoves() async throws {
        let coordinator = makeCoordinator(shell: "/bin/cat")
        let row = try coordinator.launch(cwd: "/tmp")

        coordinator.stop(row.id)
        try await waitUntil(coordinator.store.row(id: row.id) == nil)
        XCTAssertNil(terminals.session(id: row.id))
    }

    func testDismissIsExitedOnly() async throws {
        let coordinator = makeCoordinator(shell: "/bin/cat")
        let running = try coordinator.launch(cwd: "/tmp")

        coordinator.dismiss(running.id)
        XCTAssertNotNil(coordinator.store.row(id: running.id), "dismiss must not touch a running shell")

        coordinator.stop(running.id)
        try await waitUntil(coordinator.store.row(id: running.id) == nil)

        let exiting = makeCoordinator(shell: "/usr/bin/true")
        let row = try exiting.launch(cwd: "/tmp")
        try await waitUntil(exiting.store.row(id: row.id)?.state == .exited(0))
        exiting.dismiss(row.id)
        XCTAssertNil(exiting.store.row(id: row.id))
        XCTAssertNil(terminals.session(id: row.id))
    }

    func testRelaunchReplacesExitedRowWithSameCwd() async throws {
        let coordinator = makeCoordinator(shell: "/usr/bin/true")
        let row = try coordinator.launch(cwd: "/tmp")
        try await waitUntil(coordinator.store.row(id: row.id)?.state == .exited(0))

        let fresh = try coordinator.relaunch(coordinator.store.row(id: row.id)!)
        XCTAssertNil(coordinator.store.row(id: row.id), "old row replaced")
        XCTAssertEqual(fresh.cwd, "/tmp")
        XCTAssertNotEqual(fresh.id, row.id)
    }

    func testLaunchFailureLeavesNothingBehind() {
        let coordinator = makeCoordinator(shell: "/no/such/shell")
        XCTAssertThrowsError(try coordinator.launch(cwd: "/tmp"))
        XCTAssertTrue(coordinator.store.rows.isEmpty)
        XCTAssertTrue(terminals.sessions.isEmpty)
    }

    func testCommandModeRunsThroughLoginShellAndExits() async throws {
        // Command mode backs "view logs": the shell runs `-l -c <command>` so PATH/dotfiles
        // load, and the terminal becomes a normal exited card when the command ends.
        let coordinator = makeCoordinator(shell: "/bin/zsh")
        let row = try coordinator.launch(cwd: "/tmp", command: "exit 7", title: "logs: thing")

        XCTAssertEqual(row.title, "logs: thing")
        try await waitUntil(coordinator.store.row(id: row.id)?.state == .exited(7))
        XCTAssertNotNil(terminals.session(id: row.id), "output stays inspectable")
    }

    func testAPlainShellInTheHomeFolderIsNamedTilde() throws {
        let coordinator = makeCoordinator(shell: "/bin/cat")
        let row = try coordinator.launch(cwd: NSHomeDirectory())
        XCTAssertEqual(row.title, "~")
    }
}

/// Persistence: launching remembers a shell, exiting stamps it, dismissing forgets it,
/// and a previous run's entries surface as restorable rows the user can relaunch.
@MainActor
final class ShellPersistenceTests: XCTestCase {

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-shellpersist-\(UUID().uuidString)", isDirectory: true)
    }

    func testLaunchRemembersAndDismissForgets() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = ShellCoordinator(
            terminals: TerminalSessionManager(),
            manifestDir: dir,
            shellPath: { "/bin/echo" }
        )

        let row = try coordinator.launch(cwd: "/tmp", command: "npm run dev", title: "dev")
        let remembered = ShellManifest(directory: dir).entries
        XCTAssertEqual(remembered.map(\.id), [row.id])
        XCTAssertEqual(remembered.first?.command, "npm run dev", "command-mode shells relaunch as themselves")

        coordinator.store.markExited(id: row.id, code: 0)
        coordinator.dismiss(row.id)
        XCTAssertTrue(ShellManifest(directory: dir).entries.isEmpty, "dismiss forgets the entry")
    }

    func testPreviousRunSurfacesAsRestorable() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A real folder: launching into a vanished one fails loud by design.
        let cwd = tempDir()
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let seed = ShellManifest(directory: dir)
        seed.upsert(RestorableShell(
            id: "old", cwd: cwd.path, title: "proj", command: nil,
            endedAt: Date().addingTimeInterval(-60)
        ))

        let coordinator = ShellCoordinator(
            terminals: TerminalSessionManager(), manifestDir: dir, shellPath: { "/bin/echo" }
        )

        XCTAssertEqual(coordinator.restorables.map(\.id), ["old"])
        XCTAssertTrue(coordinator.store.rows.isEmpty, "a remembered shell is not a live row")

        // Relaunching consumes the restorable and starts a live shell in that folder.
        let fresh = try coordinator.restore(coordinator.restorables[0])
        XCTAssertEqual(fresh.cwd, cwd.path)
        XCTAssertTrue(coordinator.restorables.isEmpty, "restoring consumes the card")
        XCTAssertEqual(coordinator.store.rows.map(\.id), [fresh.id])
    }

    /// Stopping a shell updates its manifest entry to ended (wasActiveOnQuit: false, endedAt: Date()).
    func testStopUpdatesManifestEntryToEnded() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let coordinator = ShellCoordinator(
            terminals: TerminalSessionManager(), manifestDir: dir, shellPath: { "/bin/echo" }
        )

        let row = try coordinator.launch(cwd: "/tmp", title: "dev")
        coordinator.stop(row.id)

        let entries = ShellManifest(directory: dir).entries
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.wasActiveOnQuit, false)
        XCTAssertNotNil(entries.first?.endedAt)
        XCTAssertEqual(coordinator.restorables.map(\.id), [row.id])
    }

    /// A failed relaunch must leave the card recoverable — losing the only record of a
    /// terminal because its folder was temporarily unavailable is not acceptable.
    func testFailedRestoreKeepsTheCard() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seed = ShellManifest(directory: dir)
        seed.upsert(RestorableShell(
            id: "old", cwd: "/nonexistent-volume/proj", title: "proj",
            endedAt: Date().addingTimeInterval(-60)
        ))
        let coordinator = ShellCoordinator(
            terminals: TerminalSessionManager(), manifestDir: dir, shellPath: { "/bin/echo" }
        )

        XCTAssertThrowsError(try coordinator.restore(coordinator.restorables[0]))
        XCTAssertEqual(coordinator.restorables.map(\.id), ["old"], "the card survives a failed launch")
    }

    func testForgetDropsARestorableWithoutLaunching() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seed = ShellManifest(directory: dir)
        seed.upsert(RestorableShell(id: "old", cwd: "/tmp", title: "t", endedAt: Date()))

        let coordinator = ShellCoordinator(
            terminals: TerminalSessionManager(), manifestDir: dir, shellPath: { "/bin/echo" }
        )
        coordinator.forget(coordinator.restorables[0])

        XCTAssertTrue(coordinator.restorables.isEmpty)
        XCTAssertTrue(ShellManifest(directory: dir).entries.isEmpty, "persisted")
    }

    /// Waits until the shell process itself stands in `folder`. A child changes into its launch
    /// folder after it is forked, and until then the kernel reports the folder of the process that
    /// forked it, which a sample reads as a `cd`. A test that asserts no `cd` happened must first
    /// wait for the shell to be where it was told to start — sampling right after `launch` races it.
    private func waitUntilShellStands(
        in folder: String, terminals: TerminalSessionManager, id: String
    ) async throws {
        let expected = try XCTUnwrap(ProcessSnooper.canonicalPath(folder))
        for _ in 0..<TestWait.polls {
            if let session = terminals.session(id: id),
               ProcessSnooper.currentDirectory(ofPid: session.processId) == expected { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("the shell never reached \(folder)")
    }

    func testAShellThatChangesFolderIsRenamedAndRememberedThere() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, manifestDir: dir, shellPath: { "/bin/sh" })

        let row = try coordinator.launch(cwd: "/tmp")
        terminals.sendInput(sessionId: row.id, text: "cd /usr")
        for _ in 0..<150 {
            coordinator.sampleDirectories()
            if coordinator.store.row(id: row.id)?.cwd == "/usr" { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(coordinator.store.row(id: row.id)?.cwd, "/usr")
        XCTAssertEqual(coordinator.store.row(id: row.id)?.title, "usr")
        let entry = try XCTUnwrap(ShellManifest(directory: dir).entries.first { $0.id == row.id })
        XCTAssertEqual(entry.cwd, "/usr", "a restore reopens where the shell was left")
        XCTAssertEqual(entry.title, "usr")
    }

    /// `/tmp` is itself a symlink to `/private/tmp`, which the kernel always resolves — so a
    /// terminal launched at `/tmp` that never `cd`s must not appear to move on the first tick.
    func testALaunchFolderThatNeverChangesStaysPut() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, manifestDir: dir, shellPath: { "/bin/cat" })

        let row = try coordinator.launch(cwd: "/tmp")
        try await waitUntilShellStands(in: "/tmp", terminals: terminals, id: row.id)
        for _ in 0..<5 { coordinator.sampleDirectories() }

        XCTAssertEqual(coordinator.store.row(id: row.id)?.cwd, "/tmp", "no cd happened")
        XCTAssertEqual(coordinator.store.row(id: row.id)?.title, "tmp")
        XCTAssertEqual(ShellManifest(directory: dir).entries.first { $0.id == row.id }?.cwd, "/tmp")
    }

    /// A launch folder that is itself a symlink (e.g. `~/Desktop/projects` -> `~/Projects`) must
    /// not move the terminal on the first sample: the kernel reports the resolved target, but
    /// without a real `cd` the row should keep the symlink path it was launched with.
    func testASymlinkedLaunchFolderDoesNotMoveTheTerminalWithoutACd() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = tempDir()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let link = tempDir()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: link) }

        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, manifestDir: dir, shellPath: { "/bin/cat" })

        let row = try coordinator.launch(cwd: link.path)
        try await waitUntilShellStands(in: link.path, terminals: terminals, id: row.id)
        for _ in 0..<5 { coordinator.sampleDirectories() }

        XCTAssertEqual(coordinator.store.row(id: row.id)?.cwd, link.path, "a symlinked launch folder is not a cd")
    }

    /// Command terminals (relaunch/restore re-run their command in the stored folder) must never
    /// follow their shell into a folder it `cd`s into.
    func testACommandTerminalKeepsItsLaunchFolder() async throws {
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, shellPath: { "/bin/sh" })

        let row = try coordinator.launch(cwd: "/tmp", command: "cd /usr && exec sleep 5")
        for _ in 0..<20 {
            coordinator.sampleDirectories()
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(coordinator.store.row(id: row.id)?.cwd, "/tmp", "command terminals keep the folder they were launched in")
    }

    /// A Claude the user starts in a terminal turns it into Claude: sampling finds the process, and reads the
    /// status Claude keeps for it. The process here is `sleep` started through a link named `claude`, found by the
    /// path it was started by as a Homebrew `claude` link is (a `#!` script would read as its interpreter, and a copied
    /// system binary is killed), its status file written by the test.
    func testAClaudeStartedInATerminalReadsAsClaudeWithItsStatus() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-claude-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = bin.appendingPathComponent("claude")
        try FileManager.default.createSymbolicLink(atPath: script.path, withDestinationPath: "/bin/sleep")

        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, shellPath: { "/bin/sh" },
                                           claudeActivity: ClaudeActivityReader(directory: sessions))
        // `; true` keeps the shell from replacing itself with the program, so it runs under the shell.
        let row = try coordinator.launch(cwd: "/tmp", command: "'\(script.path)' 30; true")
        let shellPid = try XCTUnwrap(terminals.session(id: row.id)).processId
        var claudePid: pid_t?
        // The login shell runs its profile first (`path_helper` on macOS), so wait for the child that is the agent.
        for _ in 0..<250 where claudePid == nil {
            claudePid = ProcessSnooper.childPids(of: shellPid).first { ProcessSnooper.detectAgent(ofProcess: $0) == .claude }
            if claudePid == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let pid = try XCTUnwrap(claudePid, "the program never started")
        let status: [String: Any] = ["pid": Int(pid), "status": "waiting", "waitingFor": "dialog open",
                                     "statusUpdatedAt": 1_790_000_000_000]
        try JSONSerialization.data(withJSONObject: status).write(to: sessions.appendingPathComponent("\(pid).json"))

        coordinator.sampleAgents()

        let sampled = try XCTUnwrap(coordinator.store.row(id: row.id))
        XCTAssertEqual(sampled.detectedAgent, .claude)
        XCTAssertEqual(sampled.agentActivity?.state, .waiting)
        XCTAssertEqual(sampled.agentActivity?.waitingFor, "dialog open")
        XCTAssertEqual(TUIGlyph.terminal(sampled), .needsYou)
    }

    /// An agent typed into a terminal, and its `linkc-mcp` child, name the session they belong to by
    /// `LINKC_SESSION`: every shell carries its own id there, so the agent resolves to the session adopted
    /// from the terminal.
    func testAShellStartsWithItsOwnIdAsLinkCSession() async throws {
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-env-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let coordinator = ShellCoordinator(terminals: terminals, shellPath: { "/bin/sh" })

        let row = try coordinator.launch(cwd: "/tmp", command: "printf %s \"$LINKC_SESSION\" > '\(file.path)'")
        for _ in 0..<TestWait.polls where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), row.id)
    }

    func testARestoredShellStartsWithItsOwnIdAsLinkCSession() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-env-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        ShellManifest(directory: dir).upsert(RestorableShell(
            id: "remembered-id", cwd: "/tmp", title: "tmp", command: "printf %s \"$LINKC_SESSION\" > '\(file.path)'",
            wasActiveOnQuit: true))
        let coordinator = ShellCoordinator(terminals: terminals, manifestDir: dir, shellPath: { "/bin/sh" })

        coordinator.restoreActiveShells()
        for _ in 0..<TestWait.polls where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(coordinator.store.rows.map(\.id), ["remembered-id"])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "remembered-id", "a restored shell keeps its id")
    }

    /// The coordinator that adopts a terminal's agent hears of the shell's exit before the row reads as
    /// exited, so the session goes first.
    func testTheExitHookRunsBeforeTheRowIsMarkedExited() async throws {
        let terminals = TerminalSessionManager()
        defer { for session in terminals.sessions { terminals.terminate(session.id) } }
        let coordinator = ShellCoordinator(terminals: terminals, shellPath: { "/usr/bin/true" })
        var heard: [(id: String, state: ShellState?)] = []
        coordinator.onExit = { id in heard.append((id, coordinator.store.row(id: id)?.state)) }

        let row = try coordinator.launch(cwd: "/tmp")
        for _ in 0..<TestWait.polls where coordinator.store.row(id: row.id)?.state == .running {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(coordinator.store.row(id: row.id)?.state, .exited(0))
        XCTAssertEqual(heard.map(\.id), [row.id])
        XCTAssertEqual(heard.first?.state, .running, "the hook ran while the row still read as running")
    }
}
