import AppKit
import XCTest
@testable import LinkCKit

/// End-to-end wiring test: a real HTTP hook POST flows through the real HookServer, the
/// decoder, the store, the focus policy, and into a recording notification sink — exercising
/// the actual AppCoordinator glue with only the terminal spawn and the UN center faked out.
@MainActor
final class AppCoordinatorIntegrationTests: XCTestCase {

    nonisolated(unsafe) private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-model-pin-test-\(UUID().uuidString)")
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

    /// Where the hook server of every coordinator `makeCoordinator` builds caches Claude's status
    /// line: beside the test's other files, never in the user's Application Support folder.
    private var statusLineCache: URL { tempDir.appendingPathComponent("claude-status-line.json") }

    /// What Claude's status line cache holds once a report has been written to it, or nil if none
    /// is by the time the wait ends.
    private func cachedStatusLine() async throws -> Data? {
        guard try await waitUntil({ FileManager.default.fileExists(atPath: statusLineCache.path) }) else { return nil }
        return try Data(contentsOf: statusLineCache)
    }

    /// Builds a coordinator wired to a real (but un-spawned) terminal manager and a fake
    /// notification center. `isWatching` returns false so notifiable states would notify.
    private func makeCoordinator(
        sink: NotificationSink = RecordingSink(),
        claudePath: String = "/x/claude",
        settingsDir: URL = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-test-\(UUID().uuidString)"),
        manifestDir: URL? = nil,
        models: AgentModelSettings = .seeded,
        defaults: UserDefaults? = nil,
        userHome: URL? = nil,
        knownProjectsFile: KnownProjectsFile? = nil
    ) -> AppCoordinator {
        let scriptURL = tempDir.appendingPathComponent("mock_agent.sh")
        if !FileManager.default.fileExists(atPath: scriptURL.path) {
            // Emit the bracketed-paste enable sequence before handing off to `cat`, so
            // `acceptsPaste` flips true through the real SwiftTerm negotiation path — the same
            // way a live agent CLI announces support — instead of the mock always looking unready.
            // `stty -echo` matches how a real CLI's raw-mode input loop behaves: without it the
            // pty's own kernel echo doubles every injected frame (once from the kernel, once from
            // `cat`'s own copy-through), which a real agent never exhibits.
            // It also records its own argv, one argument per line, in `argv-<LINKC_SESSION>` beside
            // itself, and the two variables a Grok terminal adds in `env-<LINKC_SESSION>`, so a
            // test can check exactly what linkC launched.
            let scriptContent = "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$(dirname \"$0\")/argv-$LINKC_SESSION\"\nprintf 'CURSOR_CONFIG_DIR=%s\\nLINKC_WORKER=%s\\n' \"$CURSOR_CONFIG_DIR\" \"$LINKC_WORKER\" > \"$(dirname \"$0\")/env-$LINKC_SESSION\"\nstty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n"
            try? scriptContent.write(to: scriptURL, atomically: true, encoding: .utf8)
            var attrs = (try? FileManager.default.attributesOfItem(atPath: scriptURL.path)) ?? [:]
            attrs[.posixPermissions] = 0o755
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: scriptURL.path)
        }
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer(port: 0, statusLineCacheURL: statusLineCache),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: claudePath,
            settingsDir: settingsDir,
            userSettingsURL: FileManager.default.temporaryDirectory.appendingPathComponent("no-such-settings.json"),
            manifestDir: manifestDir ?? settingsDir,
            agentPathResolver: { _ in scriptURL.path },
            userHome: userHome,
            defaults: defaults,
            modelSettings: { models },
            modelLists: TestModelLists.none,
            // The mock negotiates paste almost immediately, but a 2s settle margin would still
            // make dispatch tests wait for real. Zero here; production keeps the default.
            deliverySettle: 0,
            turnEndQuietPeriod: 0.0,
            knownProjectsFile: knownProjectsFile,
            isWatching: { _ in false }
        )
        return coordinator
    }

    /// Fires one hook at the live server and waits for its 200 — so by the time it returns,
    /// the event has been enqueued onto the coordinator's serial stream (respond enqueues
    /// before it replies). Awaiting each in turn thus fixes enqueue order.
    private func fireHook(port: UInt16, token: String? = nil, event: String, session: String) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hook")!)
        request.httpMethod = "POST"
        request.setValue(event, forHTTPHeaderField: "X-LinkC-Event")
        request.setValue(session, forHTTPHeaderField: "X-LinkC-Session")
        if let token { request.setValue(token, forHTTPHeaderField: "X-LinkC-Token") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"session_id":"c1","cwd":"/tmp"}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    /// The lines the mock agent wrote to `<name>-<session id>` when it started, polled for up to
    /// five seconds until there are `count` of them.
    private func launchedLines(_ name: String, of session: Session, count: Int) -> [String] {
        let file = tempDir.appendingPathComponent("\(name)-\(session.id)")
        var lines: [String] = []
        let deadline = Date().addingTimeInterval(5)
        while lines.count < count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        return lines
    }

    /// Polls until `predicate` holds (or times out). Used to await async event propagation.
    private func waitUntil(_ predicate: () -> Bool, iterations: Int = TestWait.polls) async throws -> Bool {
        for _ in 0..<iterations {
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }

    /// Spoof protection: a hook POST without the per-run token gets a 200 (never block a
    /// turn) but its event is DROPPED — a local process that doesn't know the token cannot
    /// manipulate session state.
    func testHookWithoutTokenIsDropped() async throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        try coordinator.start()
        defer { coordinator.shutdown() }

        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")

        try await fireHook(port: coordinator.hookPort, token: nil, event: "session_end", session: "L1")
        try await fireHook(port: coordinator.hookPort, token: "wrong-token", event: "session_end", session: "L1")

        // Give any (incorrect) processing a beat to happen, then assert nothing changed.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(coordinator.store.session(id: "L1"), "a tokenless/badly-tokened event must not prune a session")
        XCTAssertEqual(coordinator.store.session(id: "L1")?.state, .starting)
    }

    private func finishTool(_ tool: String, on path: String, session: String, coordinator: AppCoordinator) async throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(coordinator.hookPort)/hook")!)
        request.httpMethod = "POST"
        request.setValue("tool_finished", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue(session, forHTTPHeaderField: "X-LinkC-Session")
        request.setValue(coordinator.hookToken, forHTTPHeaderField: "X-LinkC-Token")
        request.httpBody = Data(#"{"session_id":"c-\#(session)","cwd":"/repo","hook_event_name":"PostToolUse","tool_name":"\#(tool)","tool_input":{"file_path":"\#(path)"}}"#.utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(decoding: data, as: UTF8.self)
    }

    /// End to end through the coordinator's own server: B read a file, A edited it, and B's next tool call is
    /// answered with the notice. A session closed in between is told nothing.
    func testASessionsNextToolCallIsAnsweredWithTheFilesAnotherSessionEdited() async throws {
        let coordinator = makeCoordinator()
        try coordinator.start()
        defer { coordinator.shutdown() }
        for id in ["A", "B", "C"] { _ = coordinator.store.create(cwd: "/repo", title: "repo", id: id) }

        for reader in ["B", "C"] {
            let first = try await finishTool("Read", on: "/repo/a.swift", session: reader, coordinator: coordinator)
            XCTAssertEqual(first, "{}")
        }
        coordinator.cleanup(sessionId: "C", end: .stopped)
        let editor = try await finishTool("Edit", on: "/repo/a.swift", session: "A", coordinator: coordinator)
        XCTAssertEqual(editor, "{}")

        let told = try await finishTool("Read", on: "/repo/b.swift", session: "B", coordinator: coordinator)
        XCTAssertTrue(told.contains("edited these after you read them: a.swift."), told)
        let closed = try await finishTool("Read", on: "/repo/b.swift", session: "C", coordinator: coordinator)
        XCTAssertEqual(closed, "{}")
    }

    /// The notice names the editor by its conversation's title once linkC has read one.
    func testTheNoticeNamesTheEditorsConversation() async throws {
        let coordinator = makeCoordinator()
        coordinator.usageTracker = UsageTracker()
        try coordinator.start()
        defer { coordinator.shutdown() }
        for id in ["A", "B"] { _ = coordinator.store.create(cwd: "/repo", title: "repo", id: id) }
        let transcript = tempDir.appendingPathComponent("a.jsonl")
        try Data((#"{"type":"ai-title","aiTitle":"Fix the parser","sessionId":"c-A"}"# + "\n").utf8).write(to: transcript)
        coordinator.handle(HookEvent(
            kind: .userPromptSubmit, linkcSessionId: "A", claudeSessionId: "c-A", cwd: "/repo", transcriptPath: transcript.path))
        XCTAssertEqual(coordinator.usageTracker?.sessionTitle("A"), "Fix the parser")

        _ = try await finishTool("Read", on: "/repo/a.swift", session: "B", coordinator: coordinator)
        _ = try await finishTool("Edit", on: "/repo/a.swift", session: "A", coordinator: coordinator)
        let told = try await finishTool("Read", on: "/repo/b.swift", session: "B", coordinator: coordinator)
        XCTAssertTrue(told.contains("another session (Fix the parser)"), told)
    }

    /// I1: a SessionEnd hook prunes the session from the store — dead entries must not
    /// accumulate — and ending a session posts no notification.
    func testSessionEndPrunesSessionFromStore() async throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        try coordinator.start()
        defer { coordinator.shutdown() }

        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")
        XCTAssertNotNil(coordinator.store.session(id: "L1"))

        try await fireHook(port: coordinator.hookPort, token: coordinator.hookToken, event: "session_end", session: "L1")

        let removed = try await waitUntil { coordinator.store.session(id: "L1") == nil }
        XCTAssertTrue(removed, "a SessionEnd hook must prune the session from the store")
        XCTAssertTrue(sink.deliveries.isEmpty, "ending a session must not post a notification")
    }

    /// I3: events are applied strictly in arrival order. A userPromptSubmit → stop →
    /// sessionEnd sequence must settle on the terminal end (session pruned), never stick on
    /// an earlier .working/.finished state as reordered unstructured tasks could.
    func testSerialEventSequenceSettlesOnTerminalEnd() async throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        try coordinator.start()
        defer { coordinator.shutdown() }

        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")

        try await fireHook(port: coordinator.hookPort, token: coordinator.hookToken, event: "user_prompt_submit", session: "L1")
        try await fireHook(port: coordinator.hookPort, token: coordinator.hookToken, event: "stop", session: "L1")
        try await fireHook(port: coordinator.hookPort, token: coordinator.hookToken, event: "session_end", session: "L1")

        let removed = try await waitUntil { coordinator.store.session(id: "L1") == nil }
        XCTAssertTrue(removed, "the terminal SessionEnd must win — the session must not be stuck working/finished")
    }

    /// A real Stop hook POST drives the store to `.finished`, binds the claude id, and — since
    /// the user is not watching (isWatching == false) — posts exactly one notification.
    func testHookPostDrivesStoreAndNotification() async throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        try coordinator.start()
        defer { coordinator.shutdown() }

        // Seed a session the way newSession would (without launching a real terminal).
        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")

        // Fire a real Stop hook at the live server.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(coordinator.hookPort)/hook")!)
        request.httpMethod = "POST"
        request.setValue("stop", forHTTPHeaderField: "X-LinkC-Event")
        request.setValue("L1", forHTTPHeaderField: "X-LinkC-Session")
        request.setValue(coordinator.hookToken, forHTTPHeaderField: "X-LinkC-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"session_id":"c1","cwd":"/tmp","hook_event_name":"Stop"}"#.utf8)
        let (respData, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: respData, encoding: .utf8), "{}")

        let finished = try await waitUntil { coordinator.store.session(id: "L1")?.state == .finished }
        XCTAssertTrue(finished, "Stop hook should have driven session L1 to .finished")
        XCTAssertEqual(coordinator.store.session(id: "L1")?.claudeSessionId, "c1")

        // A finished session while not watching should have posted exactly one notification.
        let deliveries = sink.deliveries
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.first?.id, "L1")
        XCTAssertTrue(deliveries.first?.body.contains("finished") ?? false)
    }

    /// newSession writes the per-session settings file and launches a terminal; stopSession
    /// kills that terminal, deletes the settings file, and removes the session from the store.
    /// Uses `/bin/cat` as a stand-in for claude — a real but harmless PTY child that blocks on
    /// its input rather than exiting on its own, so the "file exists after launch" assertion
    /// isn't raced by the auto-prune that a self-exiting child would trigger.
    func testStopSessionLaunchesThenCleansUpSettingsAndSession() async throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cleanup-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: settingsDir)

        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        let settingsFile = settingsDir.appendingPathComponent("session-\(session.id).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsFile.path), "newSession must write the per-session settings file")
        XCTAssertNotNil(coordinator.terminals.session(id: session.id), "newSession must register a terminal")
        XCTAssertEqual(coordinator.terminals.selectedId, session.id, "the new session must be selected")

        coordinator.stopSession(session.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsFile.path), "stopSession must delete the per-session settings file")
        XCTAssertNil(coordinator.store.session(id: session.id), "stopSession must remove the session from the store")
        XCTAssertNil(coordinator.terminals.session(id: session.id), "stopSession must remove the terminal")
    }

    /// The launch mode maps to the right claude flag (pure mapping — no spawn needed).
    func testLaunchModeClaudeArgs() {
        XCTAssertEqual(LaunchMode.new.claudeArgs, [])
        XCTAssertEqual(LaunchMode.continueLast.claudeArgs, ["--continue"])
        XCTAssertEqual(LaunchMode.resume.claudeArgs, ["--resume"])
    }

    /// The shared arg builder used by both the new-session and restore paths. A captured claude
    /// id always wins (`--resume <id>`); otherwise the mode's own flag is used, so restore with no
    /// captured id falls back to `--continue` in the folder.
    func testLaunchArgsTableDriven() {
        let cases: [(mode: LaunchMode, resumeId: String?, expected: [String])] = [
            (.new, nil, []),
            (.continueLast, nil, ["--continue"]),
            (.resume, nil, ["--resume"]),
            (.new, "abc", ["--resume", "abc"]),
            (.continueLast, "abc", ["--resume", "abc"]),
            (.resume, "abc", ["--resume", "abc"]),
            (.new, "", []), // an empty id is not a real conversation → treat as no resume
        ]
        for c in cases {
            XCTAssertEqual(
                AppCoordinator.launchArgs(mode: c.mode, resumeId: c.resumeId),
                c.expected,
                "mode \(c.mode) resumeId \(String(describing: c.resumeId))"
            )
        }
    }

    /// A live session is recorded in the manifest but is NOT a restorable while it is running
    /// (its linkC id matches a live session). It becomes restorable only once it ends.
    func testLiveSessionIsRecordedButNotRestorable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restore-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) } // kill the /bin/cat stand-in

        XCTAssertTrue(coordinator.restorables.isEmpty, "a live session must not show as restorable")
    }

    /// The full lifecycle: create → bind claude id via a hook → stop. A fresh coordinator over the
    /// same manifest directory then surfaces it as a restorable carrying the captured claude id and
    /// an `endedAt`; dismissing it removes it for good.
    func testEndedSessionBecomesRestorableThenDismissable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restore-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        // A hook binds claude's real conversation id onto the session (and the manifest entry).
        coordinator.handle(HookEvent(kind: .stop, linkcSessionId: session.id, claudeSessionId: "cabc", cwd: cwd.path))
        coordinator.stopSession(session.id) // cleanup → endedAt stamped, entry kept

        // A brand-new coordinator (simulating a relaunch) reads the manifest from disk.
        let relaunched = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        XCTAssertEqual(relaunched.restorables.count, 1)
        let r = try XCTUnwrap(relaunched.restorables.first)
        XCTAssertEqual(r.linkcId, session.id)
        XCTAssertEqual(r.claudeSessionId, "cabc")
        XCTAssertEqual(r.cwd, ProjectPath.canonical(cwd.path))
        XCTAssertNotNil(r.endedAt, "a stopped session must carry an endedAt")

        relaunched.dismiss(r)
        XCTAssertTrue(relaunched.restorables.isEmpty)
        // Persisted: a further relaunch also sees nothing.
        XCTAssertTrue(makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir).restorables.isEmpty)
    }

    /// Restoring a card spawns a fresh live session and consumes the restorable (the new live
    /// session gets its own manifest entry; the old one is removed).
    func testRestoreConsumesRestorableAndSpawnsLiveSession() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restore-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        // Seed the manifest as a previous run would have left it.
        WorkspaceManifest(directory: dir).upsert(
            RestorableSession(linkcId: "OLD", claudeSessionId: "cabc", cwd: cwd.path, title: "proj", endedAt: Date())
        )

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        XCTAssertEqual(coordinator.restorables.count, 1)
        let r = try XCTUnwrap(coordinator.restorables.first)

        let live = try coordinator.restore(r)
        defer { coordinator.stopSession(live.id) }

        XCTAssertNotEqual(live.id, "OLD", "restore must create a fresh live session, not reuse the old id")
        XCTAssertEqual(live.cwd, ProjectPath.canonical(cwd.path))
        XCTAssertNotNil(coordinator.store.session(id: live.id), "the restored session must be live in the store")
        XCTAssertTrue(coordinator.restorables.isEmpty, "the restorable must be consumed by restoring it")
    }

    /// Restoring with `as: targetAgent` overrides the recorded agent kind.
    func testRestoreAsDifferentAgentSpawnsWithTargetAgent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restore-agent-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        WorkspaceManifest(directory: dir).upsert(
            RestorableSession(linkcId: "OLD", claudeSessionId: nil, cwd: cwd.path, title: "proj", agentKind: .claude, endedAt: Date())
        )

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        let r = try XCTUnwrap(coordinator.restorables.first)

        let live = try coordinator.restore(r, as: .shell)
        defer { coordinator.stopSession(live.id) }

        XCTAssertEqual(live.agentKind, .shell, "session must be restored with requested agent kind")
        XCTAssertEqual(coordinator.store.session(id: live.id)?.agentKind, .shell)
    }

    /// `restoreAll` restores every card; an empty restorable set makes it a no-op.
    func testRestoreAllRestoresEveryCard() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-restore-\(UUID().uuidString)")
        let cwdA = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let cwdB = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwdA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwdB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: cwdA)
            try? FileManager.default.removeItem(at: cwdB)
        }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "A", claudeSessionId: "ca", cwd: cwdA.path, title: "a", endedAt: Date()))
        seed.upsert(RestorableSession(linkcId: "B", claudeSessionId: nil, cwd: cwdB.path, title: "b", endedAt: Date()))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        XCTAssertEqual(coordinator.restorables.count, 2)

        try coordinator.restoreAll()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertTrue(coordinator.restorables.isEmpty, "restoreAll must consume every restorable")
        XCTAssertEqual(coordinator.store.sessions.count, 2, "restoreAll must spawn a live session per card")
    }

    /// I2: two id-less restorables in the same folder must NOT both launch `--continue` — the
    /// second would attach to the same conversation the first just started writing. Restore all
    /// launches one, refuses the other, and surfaces the refusal.
    func testRestoreAllRefusesSecondContinueInSameFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-collide-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        // Same-folder duplicates can no longer come from disk (load keeps one entry per
        // folder), but two id-less sessions can still end in the same folder during ONE run —
        // hooks never bound a claude id, so both would restore as `--continue`.
        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        try coordinator.newSession(cwd: cwd.path, mode: .new)
        try coordinator.newSession(cwd: cwd.path, mode: .new)
        coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
        XCTAssertEqual(coordinator.restorables.count, 2, "both ended sessions must be restorable mid-run")

        XCTAssertThrowsError(try coordinator.restoreAll(), "the second same-folder --continue must be refused and surfaced")
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.store.sessions.count, 1, "exactly one --continue may launch per folder")
        XCTAssertEqual(coordinator.restorables.count, 1, "the refused card must remain restorable")
    }

    /// A relaunch sends the loser of a claude-id contest to Earlier (see
    /// `testARelaunchBringsBackOneSessionPerConversation`). Restore all must not then bring that
    /// loser back onto the SAME conversation its winning twin already holds live.
    func testRestoreAllAfterARelaunchNeverReopensALiveClaudeConversation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-collide-id-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "A", claudeSessionId: "c1", cwd: cwd.path, title: "p", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(linkcId: "B", claudeSessionId: "c1", cwd: cwd.path, title: "p", wasActiveOnQuit: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), ["A"], "B won the relaunch contest; A is the Earlier card")

        XCTAssertThrowsError(try coordinator.restoreAll(), "restore all must not reopen a claude conversation already live")

        XCTAssertEqual(coordinator.store.sessions.filter { $0.claudeSessionId == "c1" }.count, 1,
                        "only one live session may hold this claude id")
    }

    /// Same rule for an agent that can only continue a folder's newest conversation (no captured
    /// id): a relaunch's agy loser sent to Earlier must not come back onto the folder its
    /// winning twin already occupies.
    func testRestoreAllAfterARelaunchNeverContinuesALiveAgyTwice() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-collide-agy-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "G1", cwd: cwd.path, title: "p", agentKind: .agy, wasActiveOnQuit: true))
        seed.upsert(RestorableSession(linkcId: "G2", cwd: cwd.path, title: "p", agentKind: .agy, wasActiveOnQuit: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), ["G1"], "G2 won the relaunch contest; G1 is the Earlier card")

        XCTAssertThrowsError(
            try coordinator.restoreAll(), "restore all must not run a second agy --continue in a folder with a live agy")

        XCTAssertEqual(coordinator.store.sessions.filter { $0.agentKind == .agy }.count, 1,
                        "only one live agy session may occupy this folder")
    }

    /// I3: a spawn that never happens (bad executable) must fail loud — an error, no phantom
    /// session, no phantom restorable, no orphaned settings file.
    func testLaunchWithBadClaudePathFailsLoud() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-badexec-\(UUID().uuidString)")
        let coordinator = makeCoordinator(
            sink: RecordingSink(),
            claudePath: "/nonexistent/claude-\(UUID().uuidString)",
            settingsDir: dir,
            manifestDir: dir
        )
        XCTAssertThrowsError(try coordinator.newSession(cwd: "/tmp"))
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a failed spawn must not leave a session row")
        XCTAssertTrue(coordinator.restorables.isEmpty, "a failed spawn must not manufacture a restorable")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertFalse(leftovers.contains { $0.hasPrefix("session-") }, "a failed spawn must not orphan its settings file")
    }

    /// M3: stale per-session settings files from a crashed run are swept at startup; the
    /// workspace manifest is untouched.
    func testStartupSweepRemovesOrphanedSettingsFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stale = dir.appendingPathComponent("session-stale.json")
        try Data("{}".utf8).write(to: stale)
        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "old", claudeSessionId: "c", cwd: "/tmp", title: "old", endedAt: Date()))

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        try coordinator.start()
        defer { coordinator.shutdown() }

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "orphaned session-*.json must be swept at startup")
        XCTAssertEqual(coordinator.restorables.count, 1, "the manifest must survive the sweep")
    }

    /// Coordinator-level sweep coverage: a subagent spawned mid-turn stays running through a
    /// permission pause (it may be alive behind the prompt — no sweep mid-turn) and is only
    /// swept, flagged, once the turn genuinely ends.
    func testSweepHoldsThroughPermissionPauseThenSweepsWhenTurnEnds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("t.jsonl")
        // Spawned just now: a spawn older than `UsageTracker.subagentStaleAfter` no longer counts as in flight.
        let spawn = """
        {"type":"assistant","timestamp":"\(Date().formatted(.iso8601))","message":{"content":[\
        {"type":"tool_use","id":"toolu_A","name":"Agent",\
        "input":{"description":"Survey","subagent_type":"Explore","prompt":"..."}}]}}
        """
        try "".write(to: transcript, atomically: true, encoding: .utf8)

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")

        // 1: userPromptSubmit -> working, on an empty transcript (the turn just began).
        coordinator.handle(HookEvent(
            kind: .userPromptSubmit, linkcSessionId: "L1", claudeSessionId: nil, cwd: "/tmp",
            transcriptPath: transcript.path
        ))
        XCTAssertEqual(coordinator.store.session(id: "L1")?.state, .working)

        // The spawn lands mid-turn — appended after the submit, the way real spawns arrive.
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: transcript.path))
        handle.seekToEndOfFile()
        handle.write(Data((spawn + "\n").utf8))
        try handle.close()

        // 2: notificationPermission -> waitingPermission; a mid-turn pause must not sweep.
        coordinator.handle(HookEvent(
            kind: .notificationPermission, linkcSessionId: "L1", claudeSessionId: nil, cwd: "/tmp",
            transcriptPath: transcript.path
        ))
        XCTAssertEqual(coordinator.store.session(id: "L1")?.state, .waitingPermission)
        XCTAssertTrue(tracker.sessionAgents("L1").contains(where: \.isRunning), "a permission pause must not sweep mid-turn")

        // 3: stop -> finished; in-flight subagents are preserved across stop pauses.
        coordinator.handle(HookEvent(
            kind: .stop, linkcSessionId: "L1", claudeSessionId: nil, cwd: "/tmp",
            transcriptPath: transcript.path
        ))
        XCTAssertEqual(coordinator.store.session(id: "L1")?.state, .finished)
        let runs = tracker.sessionAgents("L1")
        XCTAssertTrue(runs.contains(where: \.isRunning), "in-flight subagents are preserved across stop pauses")

        // 4: userPromptSubmit -> working; sweeps remaining runs from the previous turn.
        coordinator.handle(HookEvent(
            kind: .userPromptSubmit, linkcSessionId: "L1", claudeSessionId: nil, cwd: "/tmp",
            transcriptPath: transcript.path
        ))
        let runsAfterSubmit = tracker.sessionAgents("L1")
        XCTAssertFalse(runsAfterSubmit.contains(where: \.isRunning), "the next turn submit sweeps earlier in-flight runs")
        XCTAssertEqual(runsAfterSubmit.first?.endedBySweep, true, "the sweep must flag the run it ended")
    }

    /// A spawn already in the transcript when a prompt is submitted belongs to an earlier
    /// turn (a resumed session replays its whole history) — submit must sweep it, or it
    /// shows as "running" for however long the new turn takes.
    func testPromptSubmitSweepsRunsFromEarlierTurns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("t.jsonl")
        let staleSpawn = """
        {"type":"assistant","timestamp":"2026-07-21T04:00:00Z","message":{"content":[\
        {"type":"tool_use","id":"toolu_OLD","name":"Agent",\
        "input":{"description":"Ancient","subagent_type":"Explore","prompt":"..."}}]}}
        """
        try (staleSpawn + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let tracker = UsageTracker()
        coordinator.usageTracker = tracker
        _ = coordinator.store.create(cwd: "/tmp", title: "api", id: "L1")

        coordinator.handle(HookEvent(
            kind: .userPromptSubmit, linkcSessionId: "L1", claudeSessionId: nil, cwd: "/tmp",
            transcriptPath: transcript.path
        ))

        let runs = tracker.sessionAgents("L1")
        XCTAssertEqual(runs.count, 1, "the historical spawn must still be parsed")
        XCTAssertFalse(runs.contains(where: \.isRunning), "prompt submit must sweep pre-turn runs")
        XCTAssertEqual(runs.first?.endedBySweep, true)
    }

    /// prepareForShutdown snapshots all active sessions to the manifest with wasActiveOnQuit == true,
    /// samples live foreground agents, and persists the selected session ID to UserDefaults.
    func testPrepareForShutdownPersistsActiveSessionsWithLiveAgentAndActiveOnQuit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaults = InMemoryUserDefaults()
        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir, defaults: defaults)
        _ = coordinator.store.create(cwd: "/tmp/project1", title: "p1", id: "L1", agentKind: .claude)
        coordinator.store.apply(HookEvent(kind: .userPromptSubmit, linkcSessionId: "L1", claudeSessionId: "c1", cwd: "/tmp/project1"))

        _ = coordinator.store.create(cwd: "/tmp/project2", title: "p2", id: "L2", agentKind: .cursor)
        _ = coordinator.terminals.makeSession(id: "L2", cwd: "/tmp/project2", title: "p2", agentKind: .cursor)

        _ = coordinator.store.create(cwd: "/tmp/project3", title: "p3", id: "L3", agentKind: .agy)
        coordinator.store.apply(HookEvent(kind: .sessionEnd, linkcSessionId: "L3", claudeSessionId: nil, cwd: "/tmp/project3"))

        coordinator.prepareForShutdown(selectedId: "L2")

        XCTAssertEqual(defaults.string(forKey: AppCoordinator.lastSelectedSessionKey), "L2")

        let entries = coordinator.manifest.entries
        guard let entry1 = entries.first(where: { $0.linkcId == "L1" }) else {
            return XCTFail("Missing manifest entry for L1")
        }
        XCTAssertTrue(entry1.wasActiveOnQuit)
        XCTAssertNil(entry1.endedAt)
        XCTAssertEqual(entry1.agentKind, .claude)
        XCTAssertEqual(entry1.claudeSessionId, "c1")
        XCTAssertEqual(entry1.cwd, "/tmp/project1")

        guard let entry2 = entries.first(where: { $0.linkcId == "L2" }) else {
            return XCTFail("Missing manifest entry for L2")
        }
        XCTAssertTrue(entry2.wasActiveOnQuit)
        XCTAssertNil(entry2.endedAt)
        XCTAssertEqual(entry2.agentKind, .cursor)

        let entry3 = entries.first(where: { $0.linkcId == "L3" })
        XCTAssertFalse(entry3?.wasActiveOnQuit ?? false)

        // Verify disk persistence to workspace.json
        let fileURL = dir.appendingPathComponent("workspace.json")
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let diskEntries = try decoder.decode([RestorableSession].self, from: data)
        XCTAssertTrue(diskEntries.contains { $0.linkcId == "L1" && $0.wasActiveOnQuit && $0.endedAt == nil })
        XCTAssertTrue(diskEntries.contains { $0.linkcId == "L2" && $0.wasActiveOnQuit && $0.endedAt == nil })
    }

    /// ShellCoordinator.prepareForShutdown snapshots all running shells with wasActiveOnQuit == true and detected agents.
    func testShellCoordinatorPrepareForShutdownPersistsRunningShells() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shell-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let terminals = TerminalSessionManager()
        let shellCoordinator = ShellCoordinator(terminals: terminals, manifestDir: dir)

        _ = shellCoordinator.store.add(id: "S1", cwd: "/tmp/shell1", title: "sh1", command: "npm run dev")
        shellCoordinator.store.updateDetectedAgent(id: "S1", agent: .codex)

        _ = shellCoordinator.store.add(id: "S2", cwd: "/tmp/shell2", title: "sh2", command: nil)
        shellCoordinator.store.markExited(id: "S2", code: 0)

        shellCoordinator.prepareForShutdown()

        guard let entries = shellCoordinator.manifest?.entries else {
            return XCTFail("Shell manifest should exist")
        }

        guard let shell1 = entries.first(where: { $0.id == "S1" }) else {
            return XCTFail("Missing shell manifest entry for S1")
        }
        XCTAssertTrue(shell1.wasActiveOnQuit)
        XCTAssertNil(shell1.endedAt)
        XCTAssertEqual(shell1.detectedAgent, .codex)
        XCTAssertEqual(shell1.command, "npm run dev")

        let shell2 = entries.first(where: { $0.id == "S2" })
        XCTAssertFalse(shell2?.wasActiveOnQuit ?? false)

        // Verify disk persistence to shells.json
        let fileURL = dir.appendingPathComponent("shells.json")
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let diskEntries = try decoder.decode([RestorableShell].self, from: data)
        XCTAssertTrue(diskEntries.contains { $0.id == "S1" && $0.wasActiveOnQuit && $0.detectedAgent == .codex && $0.endedAt == nil })
    }

    /// AppCoordinator.shutdown() invokes prepareForShutdown() to persist active sessions.
    func testAppCoordinatorShutdownCallsPrepareForShutdown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shutdown-call-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        _ = coordinator.store.create(cwd: "/tmp/proj", title: "proj", id: "L4", agentKind: .agy)

        coordinator.shutdown()

        let entries = coordinator.manifest.entries
        guard let entry = entries.first(where: { $0.linkcId == "L4" }) else {
            return XCTFail("Missing manifest entry for L4")
        }
        XCTAssertTrue(entry.wasActiveOnQuit)
        XCTAssertNil(entry.endedAt)
        XCTAssertEqual(entry.agentKind, .agy)
    }

    /// On start(), AppCoordinator automatically revives sessions marked wasActiveOnQuit into live sessions with their saved agentKind.
    func testStartRevivesActiveSessionsFromManifest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-revive-\(UUID().uuidString)")
        let cwd1 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd1-\(UUID().uuidString)")
        let cwd2 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd1)
            try? FileManager.default.removeItem(at: cwd2)
        }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(
            linkcId: "ACT1",
            claudeSessionId: "c1",
            cwd: cwd1.path,
            title: "p1",
            agentKind: .claude,
            wasActiveOnQuit: true,
            endedAt: Date(timeIntervalSince1970: 1000)
        ))
        seed.upsert(RestorableSession(
            linkcId: "ACT2",
            claudeSessionId: nil,
            cwd: cwd2.path,
            title: "p2",
            agentKind: .shell,
            wasActiveOnQuit: true,
            endedAt: nil
        ))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        try coordinator.start()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.store.sessions.count, 2)
        let s1 = coordinator.store.session(id: "ACT1")
        XCTAssertNotNil(s1)
        XCTAssertEqual(s1?.agentKind, .claude)
        XCTAssertEqual(s1?.cwd, ProjectPath.canonical(cwd1.path))

        let s2 = coordinator.store.session(id: "ACT2")
        XCTAssertNotNil(s2)
        XCTAssertEqual(s2?.agentKind, .shell)
        XCTAssertEqual(s2?.cwd, ProjectPath.canonical(cwd2.path))

        // Live revived sessions remain wasActiveOnQuit == true and endedAt nil while live
        XCTAssertEqual(coordinator.manifest.entries.first(where: { $0.linkcId == "ACT1" })?.wasActiveOnQuit, true)
        XCTAssertEqual(coordinator.manifest.entries.first(where: { $0.linkcId == "ACT2" })?.wasActiveOnQuit, true)
        XCTAssertNil(coordinator.manifest.entries.first(where: { $0.linkcId == "ACT1" })?.endedAt)
        XCTAssertNil(coordinator.manifest.entries.first(where: { $0.linkcId == "ACT2" })?.endedAt)
    }

    /// ShellCoordinator.restoreActiveShells() revives active shells with wasActiveOnQuit == true, as fresh shells: the
    /// agent that ran in one before the quit is not running in the new one, so it does not read as that agent.
    func testShellCoordinatorRestoreActiveShellsRevivesShells() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shell-restore-\(UUID().uuidString)")
        let cwd1 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd1-\(UUID().uuidString)")
        let cwd2 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd1)
            try? FileManager.default.removeItem(at: cwd2)
        }

        let seed = ShellManifest(directory: dir)
        seed.upsert(RestorableShell(
            id: "SH1",
            cwd: cwd1.path,
            title: "sh1",
            command: "echo test",
            wasActiveOnQuit: true,
            detectedAgent: .codex,
            endedAt: Date(timeIntervalSince1970: 2000)
        ))
        seed.upsert(RestorableShell(
            id: "SH2",
            cwd: cwd2.path,
            title: "sh2",
            command: nil,
            wasActiveOnQuit: false,
            detectedAgent: nil,
            endedAt: Date()
        ))

        let terminals = TerminalSessionManager()
        let shellCoordinator = ShellCoordinator(terminals: terminals, manifestDir: dir)
        shellCoordinator.restoreActiveShells()
        defer { shellCoordinator.store.rows.forEach { shellCoordinator.stop($0.id) } }

        XCTAssertTrue(shellCoordinator.store.rows.contains(where: { $0.id == "SH1" }))
        XCTAssertNil(shellCoordinator.store.row(id: "SH1")?.detectedAgent)
        XCTAssertEqual(terminals.session(id: "SH1")?.sampleForegroundAgent(fresh: true), .shell,
                       "a revived shell does not fall back to the agent it ran before")
        XCTAssertTrue(terminals.sessions.contains(where: { $0.id == "SH1" }))

        // Inactive shell should NOT have been revived into store
        XCTAssertFalse(shellCoordinator.store.rows.contains(where: { $0.id == "SH2" }))

        // Live revived shells remain wasActiveOnQuit == true and endedAt nil while live
        XCTAssertEqual(shellCoordinator.manifest?.entries.first(where: { $0.id == "SH1" })?.wasActiveOnQuit, true)
        XCTAssertNil(shellCoordinator.manifest?.entries.first(where: { $0.id == "SH1" })?.endedAt)
    }

    /// LinkCLastSelectedSessionId in UserDefaults restores tab selection on start().
    func testStartRestoresTabSelectionFromUserDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-tabsel-\(UUID().uuidString)")
        let cwd1 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd1-\(UUID().uuidString)")
        let cwd2 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd1)
            try? FileManager.default.removeItem(at: cwd2)
        }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(
            linkcId: "TAB1",
            claudeSessionId: nil,
            cwd: cwd1.path,
            title: "t1",
            agentKind: .claude,
            wasActiveOnQuit: true,
            endedAt: nil
        ))
        seed.upsert(RestorableSession(
            linkcId: "TAB2",
            claudeSessionId: nil,
            cwd: cwd2.path,
            title: "t2",
            agentKind: .claude,
            wasActiveOnQuit: true,
            endedAt: nil
        ))

        let defaults = InMemoryUserDefaults()
        defaults.set("TAB1", forKey: AppCoordinator.lastSelectedSessionKey)

        let coordinator = makeCoordinator(
            sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir, defaults: defaults
        )
        try coordinator.start()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.terminals.selectedId, "TAB1")
    }

    /// A coordinator built without defaults remembers nothing and reads nothing: the tab it
    /// restores can never depend on what another test — or the developer's own linkC — left in the
    /// real `UserDefaults.standard` domain, which every test process on the machine shares.
    func testACoordinatorWithoutDefaultsNeverTouchesTheStandardDomain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-nodefaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let selected = "SEL-\(UUID().uuidString)"
        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        _ = coordinator.terminals.makeSession(id: selected, cwd: "/tmp", title: "t", agentKind: .claude)
        coordinator.prepareForShutdown(selectedId: selected)

        XCTAssertNotEqual(
            UserDefaults.standard.string(forKey: AppCoordinator.lastSelectedSessionKey), selected,
            "the selection went to the real standard domain")
    }

    /// An invalid or missing directory gracefully leaves the session in restorables without throwing.
    func testInvalidDirectoryLeavesSessionInRestorablesWithoutThrowing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-invalid-dir-\(UUID().uuidString)")
        let badCwd = "/nonexistent/path-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(
            linkcId: "BAD1",
            claudeSessionId: nil,
            cwd: badCwd,
            title: "bad",
            agentKind: .claude,
            wasActiveOnQuit: true,
            endedAt: nil
        ))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        XCTAssertNoThrow(try coordinator.start())
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        XCTAssertTrue(coordinator.restorables.contains(where: { $0.linkcId == "BAD1" }))
        XCTAssertEqual(coordinator.manifest.entries.first(where: { $0.linkcId == "BAD1" })?.wasActiveOnQuit, false)
    }

    /// Newly launched sessions immediately write to disk with wasActiveOnQuit == true and endedAt == nil.
    func testNewlyLaunchedSessionImmediatelyWritesToDiskWithActiveOnQuit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-launch-persist-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd)
        }

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) }

        // Manifest in memory:
        let inMemory = coordinator.manifest.entries.first { $0.linkcId == session.id }
        XCTAssertEqual(inMemory?.wasActiveOnQuit, true)
        XCTAssertNil(inMemory?.endedAt)

        // On disk:
        let fileURL = dir.appendingPathComponent("workspace.json")
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let diskEntries = try decoder.decode([RestorableSession].self, from: data)
        let diskEntry = diskEntries.first { $0.linkcId == session.id }
        XCTAssertEqual(diskEntry?.wasActiveOnQuit, true, "newly launched session must immediately write wasActiveOnQuit == true to disk")
        XCTAssertNil(diskEntry?.endedAt, "newly launched session must have endedAt == nil on disk")
    }

    /// Auto-spawn revives sessions with their respective agent kinds (claude, shell, agy, cursor, codex).
    func testAutoSpawnRevivesMultipleAgentKinds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-multi-revive-\(UUID().uuidString)")
        let cwd1 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd1-\(UUID().uuidString)")
        let cwd2 = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd1)
            try? FileManager.default.removeItem(at: cwd2)
        }

        let manifest = WorkspaceManifest(directory: dir)
        manifest.upsert(RestorableSession(
            linkcId: "S_CLAUDE",
            claudeSessionId: "cid1",
            cwd: cwd1.path,
            title: "ClaudeProj",
            agentKind: .claude,
            wasActiveOnQuit: true,
            endedAt: nil
        ))
        manifest.upsert(RestorableSession(
            linkcId: "S_SHELL",
            claudeSessionId: nil,
            cwd: cwd2.path,
            title: "ShellProj",
            agentKind: .shell,
            wasActiveOnQuit: true,
            endedAt: nil
        ))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        try coordinator.start()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.store.sessions.count, 2, "both sessions must auto-spawn")
        XCTAssertEqual(coordinator.store.session(id: "S_CLAUDE")?.agentKind, .claude)
        XCTAssertEqual(coordinator.store.session(id: "S_SHELL")?.agentKind, .shell)
    }

    /// Manual restore allows selecting any agent (e.g. restoring Claude session as Shell or vice versa).
    func testManualRestoreAllowsAnyAgentSelection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-manual-agent-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd)
        }

        let manifest = WorkspaceManifest(directory: dir)
        manifest.upsert(RestorableSession(
            linkcId: "ENDED1",
            claudeSessionId: nil,
            cwd: cwd.path,
            title: "EndedProj",
            agentKind: .claude,
            wasActiveOnQuit: false,
            endedAt: Date()
        ))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        XCTAssertEqual(coordinator.restorables.count, 1)
        let r = try XCTUnwrap(coordinator.restorables.first)

        // Restore as a Shell agent
        let restored = try coordinator.restore(r, as: .shell)
        defer { coordinator.stopSession(restored.id) }

        XCTAssertEqual(restored.agentKind, .shell, "must be restored as .shell")
        XCTAssertEqual(coordinator.store.session(id: restored.id)?.agentKind, .shell)
        XCTAssertTrue(coordinator.restorables.isEmpty, "restorable must be consumed")
    }

    func testNonClaudeAgentStateSamplingAndFocus() throws {
        let sink = RecordingSink()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-test-sampling-\(UUID().uuidString)")
        let coordinator = makeCoordinator(sink: sink, settingsDir: dir)
        defer {
            coordinator.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }

        // Create an AGY session
        let s = coordinator.store.create(cwd: "/tmp", title: "AGY Session", id: "A1", agentKind: .agy)
        _ = coordinator.terminals.makeSession(id: "A1", cwd: "/tmp", title: "AGY Session", agentKind: .agy)

        // Initial state is .starting
        XCTAssertEqual(s.state, .starting)
        XCTAssertEqual(s.state.bucket, .idle)

        // Simulate active working state
        coordinator.store.updateState(id: "A1", to: .working)
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state.bucket, .active)

        // Calling sampleAgentStates with no live activity transitions from .working to .finished (.needsYou)
        coordinator.sampleAgentStates()
        coordinator.sampleAgentStates()
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state, .finished)
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state.bucket, .needsYou)
        XCTAssertEqual(sink.deliveries.count, 1, "Should notify when agent finishes")

        // When user focuses the finished session, it transitions to .ready (.idle)
        coordinator.focusSession("A1")
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state, .ready)
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state.bucket, .idle)
    }

    /// A torn-off window opens a session the way its tab does, but the panel's selection stays put: the
    /// worker stays a worker (opening is not typing) and a finished non-Claude session reads as seen
    /// (bringing the app forward needs a running NSApp, which tests don't have).
    func testAcknowledgingASessionOpensItWithoutSelectingIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-ack-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        let bystander = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer {
            coordinator.stopSession(worker.id)
            coordinator.stopSession(bystander.id)
            coordinator.shutdown()
        }
        _ = coordinator.store.create(cwd: "/tmp", title: "AGY Session", id: "A1", agentKind: .agy)
        _ = coordinator.terminals.makeSession(id: "A1", cwd: "/tmp", title: "AGY Session", agentKind: .agy)
        coordinator.store.updateState(id: "A1", to: .finished)
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state.bucket, .needsYou)
        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, true)

        coordinator.terminals.select(bystander.id)
        var focused: [String] = []
        coordinator.onSessionFocused = { focused.append($0) }

        coordinator.acknowledgeSession(worker.id)
        coordinator.acknowledgeSession("A1")

        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, true, "opening a worker leaves it a worker")
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }?.isWorker, true,
                       "in the manifest too")
        XCTAssertEqual(coordinator.store.session(id: "A1")?.state, .ready)
        XCTAssertEqual(coordinator.terminals.selectedId, bystander.id, "the selection did not move")
        XCTAssertTrue(focused.isEmpty, "acknowledging is not focusing: onSessionFocused stays quiet")
    }

    /// A notification click calls `focusSession` directly, never `AppModel.focus` — the only
    /// place that clears an open Board/screen. `onSessionFocused` is the seam that lets the UI
    /// layer react to a focus however it happened, so a notification click can't leave a stale
    /// screen on top of the session it just switched to.
    func testFocusSessionInvokesOnSessionFocusedCallback() throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        _ = coordinator.store.create(cwd: "/tmp", title: "s", id: "S1")
        _ = coordinator.terminals.makeSession(id: "S1", cwd: "/tmp", title: "s", agentKind: .claude)

        var focused: [String] = []
        coordinator.onSessionFocused = { focused.append($0) }

        coordinator.focusSession("S1")

        XCTAssertEqual(focused, ["S1"], "focusSession must call onSessionFocused with the focused id")
    }

    /// An ended session's id selects nothing, but the callback still hears it: the UI compares it
    /// with the selection before acting (a stale notification must not open the selection's split).
    func testFocusingAnIdThatSelectsNothingStillReportsThatId() throws {
        let sink = RecordingSink()
        let coordinator = makeCoordinator(sink: sink)
        defer { coordinator.shutdown() }

        _ = coordinator.store.create(cwd: "/tmp", title: "s", id: "S1")
        _ = coordinator.terminals.makeSession(id: "S1", cwd: "/tmp", title: "s", agentKind: .claude)
        coordinator.focusSession("S1")

        var focused: [String] = []
        coordinator.onSessionFocused = { focused.append($0) }
        coordinator.focusSession("GONE")

        XCTAssertEqual(focused, ["GONE"])
        XCTAssertEqual(coordinator.terminals.selectedId, "S1", "an unknown id leaves the selection where it was")
    }

    func testPersistentChildProcessesDoNotKeepSessionStuckInWorking() throws {
        let sink = RecordingSink()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-test-idle-\(UUID().uuidString)")
        let coordinator = makeCoordinator(sink: sink, settingsDir: dir)
        defer {
            coordinator.shutdown()
            try? FileManager.default.removeItem(at: dir)
        }

        // Create a Cursor session
        let s = coordinator.store.create(cwd: "/tmp", title: "Cursor Project", id: "C1", agentKind: .cursor)
        _ = coordinator.terminals.makeSession(id: "C1", cwd: "/tmp", title: "Cursor Project", agentKind: .cursor)

        // Initial state is .starting (.idle bucket)
        XCTAssertEqual(s.state, .starting)
        XCTAssertEqual(s.state.bucket, .idle)

        // When sampleAgentStates is called on an idle terminal with no live spinner,
        // it must never transition to .working or .active
        coordinator.sampleAgentStates()
        XCTAssertNotEqual(coordinator.store.session(id: "C1")?.state.bucket, .active, "Session must not be placed in .working when terminal has no live activity")
        XCTAssertEqual(coordinator.store.session(id: "C1")?.state.bucket, .idle)
    }

    /// A teammate launches in the background: the terminal the user is looking at stays on screen,
    /// and with nothing selected the overview stays up. Selecting the teammate raised the panel
    /// over the user's work on every relay spawn.
    func testSpawnTeammateDoesNotSwitchTheSelectedTerminal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-teammate-select-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd)
        }

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }
        let viewed = try coordinator.newSession(cwd: cwd.path, agent: .claude, mode: .new)
        XCTAssertEqual(coordinator.terminals.selectedId, viewed.id)

        let teammate = try coordinator.spawnTeammate(in: cwd.path, agent: .claude)
        XCTAssertNotNil(coordinator.terminals.session(id: teammate.id), "the teammate must still get a terminal")
        XCTAssertEqual(coordinator.terminals.selectedId, viewed.id, "spawning a teammate must not switch the screen to it")

        coordinator.terminals.deselect()
        _ = try coordinator.spawnTeammate(in: cwd.path, agent: .claude)
        XCTAssertNil(coordinator.terminals.selectedId, "spawning a teammate must not leave the overview")
    }

    /// spawnTeammate finds the active session in the workspace, captures source agent and output,
    /// writes a handoff memo into .linkc/HANDOFF.md, and launches a new session.
    func testSpawnTeammateWritesHandoffAndSpawnsSession() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-spawn-teammate-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: cwd)
        }

        // Initialize git in cwd so git status can be inspected
        let initProcess = Process()
        initProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        initProcess.arguments = ["init"]
        initProcess.currentDirectoryURL = cwd
        try? initProcess.run()
        initProcess.waitUntilExit()

        // Create an untracked file so git status -s has output
        let testFile = cwd.appendingPathComponent("test.txt")
        try "hello".write(to: testFile, atomically: true, encoding: .utf8)

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        let s1 = try coordinator.newSession(cwd: cwd.path, agent: .claude, mode: .new)

        // Spawn a teammate session in the same workspace as .shell (which resolves to /bin/zsh)
        let s2 = try coordinator.spawnTeammate(in: cwd.path, agent: .shell)
        defer {
            coordinator.stopSession(s1.id)
            coordinator.stopSession(s2.id)
        }

        XCTAssertEqual(s2.agentKind, .shell)
        XCTAssertEqual((s2.cwd as NSString).standardizingPath, (cwd.path as NSString).standardizingPath)
        XCTAssertEqual(coordinator.store.sessions.count, 2)

        // Verify .linkc/HANDOFF.md exists and contains expected sections
        let handoffURL = cwd.appendingPathComponent(".linkc/HANDOFF.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: handoffURL.path), "HANDOFF.md should be written")

        let handoffContent = try String(contentsOf: handoffURL, encoding: .utf8)
        XCTAssertTrue(handoffContent.contains("# Project Handoff Memo"))
        XCTAssertTrue(handoffContent.contains("**Source Agent:** [CLAUDE] Claude Code"))
        XCTAssertTrue(handoffContent.contains("## Git Status Summary"))
        XCTAssertTrue(handoffContent.contains("test.txt"))

        // Verify ProjectGroup groups the sessions in this workspace
        let groups = ProjectGroup.group(sessions: coordinator.store.sessions)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.sessions.count, 2)
    }

    @MainActor
    func testSpawningForATierPinsTheSessionToThatModel() throws {
        let coordinator = makeCoordinator(models: .seeded)
        defer { coordinator.shutdown() }

        // .deep: codex's only configured tier in the seed — light and standard are deliberately
        // left unconfigured (see AgentModelSettings.seeded).
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new, tier: .deep)

        XCTAssertEqual(session.modelTier, .deep)
        XCTAssertEqual(session.model, "gpt-6-astra")
    }

    /// End to end: the argv a Codex terminal is really started with names its own session to
    /// linkC's tool server.
    @MainActor
    func testACodexSessionIsLaunchedNamingItsSession() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)

        let expected = ["--dangerously-bypass-approvals-and-sandbox", "-c", "check_for_update_on_startup=false",
                        "-c", "mcp_servers.linkc-multiplier.env.LINKC_SESSION=\"\(session.id)\"",
                        "-c", "mcp_servers.linkc-browser.env.LINKC_SESSION=\"\(session.id)\""]
        let argvFile = tempDir.appendingPathComponent("argv-\(session.id)")
        var argv: [String] = []
        let deadline = Date().addingTimeInterval(5)
        while argv.count < expected.count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            argv = ((try? String(contentsOf: argvFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        XCTAssertEqual(argv, expected)
    }

    @MainActor
    func testASessionSpawnedWithNoTierIsNotPinned() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)

        XCTAssertNil(session.modelTier)
        XCTAssertNil(session.model)
    }

    /// A Grok worker runs Cursor's CLI pinned to its tier's Grok model, in its own Cursor folder,
    /// marked as Grok for linkC's tool server.
    @MainActor
    func testAGrokSessionLaunchesCursorsCLIOnItsTierInItsOwnFolder() throws {
        let home = tempDir.appendingPathComponent("home")
        let coordinator = makeCoordinator(userHome: home)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .new, tier: .deep)

        XCTAssertEqual(session.agentKind, .grok)
        XCTAssertEqual(session.model, "grok-4.7-xhigh")
        XCTAssertEqual(session.modelTier, .deep)
        let folder = home.appendingPathComponent(".cursor-grok")
        XCTAssertEqual(launchedLines("argv", of: session, count: 6),
                       ["agent", "--yolo", "--trust", "--approve-mcps", "--model", "grok-4.7-xhigh"])
        XCTAssertEqual(launchedLines("env", of: session, count: 2),
                       ["CURSOR_CONFIG_DIR=\(folder.path)", "LINKC_WORKER=grok"])
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue, "linkC makes Grok's folder before the first launch")
    }

    /// With no tier, a Grok session still names its model — on a fresh `~/.cursor-grok`, Cursor's
    /// own default is Auto, not Grok. Continuing or resuming a Grok chat takes the default tier the
    /// same way. No tier was asked for, so none is recorded: like a Claude, Codex or agy session the
    /// user opened, it is never handed a delegated task meant for a tier.
    @MainActor
    func testAGrokSessionWithNoTierRunsOnItsDefaultTier() throws {
        let coordinator = makeCoordinator(userHome: tempDir.appendingPathComponent("home"))
        defer { coordinator.shutdown() }

        let fresh = try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .new)
        XCTAssertEqual(fresh.model, "grok-4.7-medium")
        XCTAssertNil(fresh.modelTier, "a tier the user never asked for must not make their session a task carrier")
        XCTAssertEqual(launchedLines("argv", of: fresh, count: 6),
                       ["agent", "--yolo", "--trust", "--approve-mcps", "--model", "grok-4.7-medium"])

        let continued = try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .continueLast)
        XCTAssertEqual(launchedLines("argv", of: continued, count: 7),
                       ["agent", "--yolo", "--trust", "--approve-mcps", "--continue", "--model", "grok-4.7-medium"])

        let resumed = try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .resume)
        XCTAssertEqual(launchedLines("argv", of: resumed, count: 7),
                       ["agent", "--yolo", "--trust", "--approve-mcps", "--resume", "--model", "grok-4.7-medium"])
    }

    @MainActor
    func testAGrokSessionWithNoModelForItsTierIsRefused() throws {
        var models = AgentModelSettings.seeded
        models.setModel("", for: .grok, tier: .standard)
        let coordinator = makeCoordinator(models: models, userHome: tempDir.appendingPathComponent("home"))
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains("no model configured for grok tier standard — set it in linkC settings"),
                          String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a refused launch leaves no session behind")
    }

    /// Without its own folder, Grok's `--model` would become the user's own Cursor default, so a
    /// folder linkC cannot make stops the launch.
    @MainActor
    func testAGrokSessionWhoseFolderCannotBeMadeIsRefused() throws {
        let notAFolder = tempDir.appendingPathComponent("home-is-a-file")
        try Data("x".utf8).write(to: notAFolder)
        let coordinator = makeCoordinator(userHome: notAFolder)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains(".cursor-grok"), String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a failed launch leaves no session behind")
    }

    @MainActor
    func testAGrokSessionWithNoHomeFolderIsRefused() throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .grok, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains("Grok needs a home folder"), String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
    }

    @MainActor
    func testOnlyAGrokSessionGetsGrokEnvironment() throws {
        let home = tempDir.appendingPathComponent("home")
        let coordinator = makeCoordinator(userHome: home)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)

        let env = launchedLines("env", of: session, count: 2)
        XCTAssertEqual(env.last, "LINKC_WORKER=")
        XCTAssertFalse(env.contains("CURSOR_CONFIG_DIR=\(home.appendingPathComponent(".cursor-grok").path)"), "\(env)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".cursor-grok").path))
    }

    /// For Codex, `.continueLast`/`.resume` argv starts with the `resume` subcommand, so
    /// appending `--model <id>` after it (as `launch` does for `.new`) would put the flag in
    /// the wrong place — after the subcommand rather than before it. No caller pairs a tier
    /// with anything but `.new` today; this combination is refused outright rather than ever
    /// building that argv, and no session or terminal is created when it is.
    @MainActor
    func testATierCannotBeCombinedWithContinueOrResume() throws {
        let coordinator = makeCoordinator(models: .seeded)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .continueLast, tier: .deep)) { error in
            guard case LinkCError.process(let message) = error else {
                return XCTFail("Expected LinkCError.process, got: \(error)")
            }
            XCTAssertTrue(message.contains("tier"), message)
        }
        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .resume, tier: .deep))

        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a refused launch must leave no ghost session")
    }

    /// A session restarted with a saved conversation id keeps it through a save made before any
    /// hook has reported — that save used to write nil over the id it was resumed with.
    func testARestartedSessionKeepsItsIdThroughASaveBeforeAnyHook() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-keepid-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        WorkspaceManifest(directory: dir).upsert(RestorableSession(
            linkcId: "L1", claudeSessionId: "conv-1", cwd: cwd.path, title: "p", wasActiveOnQuit: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }
        coordinator.prepareForShutdown()

        XCTAssertEqual(coordinator.store.session(id: "L1")?.claudeSessionId, "conv-1")
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == "L1" }?.claudeSessionId, "conv-1")
    }

    /// Opening a worker's terminal (its tab, a notification, a split pane) is only looking at it: it stays a
    /// worker, in memory and on disk, so the agent that delegated to it can still close it. Only typing
    /// into it makes it the user's.
    func testOpeningAWorkerLeavesItAWorker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-adopt-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer { coordinator.stopSession(worker.id) }

        coordinator.focusSession(worker.id)
        coordinator.acknowledgeSession(worker.id)

        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, true)
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }?.isWorker, true)
    }

    /// A full-screen program with no mouse reporting (agy's TUI) gets the scroll wheel as arrow keys from
    /// the terminal. Scrolling to read it is not the user typing: the worker stays a worker.
    func testScrollingOverAFullScreenProgramLeavesAWorkerAWorker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-adopt-scroll-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer { coordinator.stopSession(worker.id) }
        let view = try XCTUnwrap(coordinator.terminals.session(id: worker.id)?.terminalView)
        view.feed(text: "\u{1b}[?1049h")   // the program switches to the alternate screen, as agy does
        XCTAssertTrue(view.getTerminal().isCurrentBufferAlternate, "the scroll below must reach the arrow-key path")

        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))

        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, true)
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }?.isWorker, true)
    }

    /// Typing into a worker is the user using it: it becomes theirs, in memory and on disk.
    func testTypingIntoAWorkerMakesItTheUsers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-adopt-typing-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        let bystander = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer {
            coordinator.stopSession(worker.id)
            coordinator.stopSession(bystander.id)
        }

        coordinator.terminals.session(id: worker.id)?.terminalView.send(txt: "x")

        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, false)
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }?.isWorker, false)
        XCTAssertEqual(coordinator.store.session(id: bystander.id)?.isWorker, true, "another worker is not the user's")
    }

    /// What linkC types into a worker (a brief, a note, a model switch) is not the user using it.
    func testTextLinkCTypesIntoAWorkerDoesNotMakeItTheUsers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-adopt-inject-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer { coordinator.stopSession(worker.id) }

        coordinator.terminals.sendInput(sessionId: worker.id, text: "linkc brief for the worker")
        let echoed = try await waitUntil {
            coordinator.terminals.session(id: worker.id)?.recentOutput(lines: 10).contains("linkc brief for the worker") ?? false
        }
        XCTAssertTrue(echoed, "the input plan never finished")

        XCTAssertEqual(coordinator.store.session(id: worker.id)?.isWorker, true)
        XCTAssertEqual(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }?.isWorker, true)
    }

    /// A worker that ends leaves nothing under Earlier; the user's session does.
    func testAStoppedWorkerLeavesNothingUnderEarlier() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-worker-end-\(UUID().uuidString)")
        let cwdA = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let cwdB = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwdA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwdB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: cwdA)
            try? FileManager.default.removeItem(at: cwdB)
        }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwdA.path, agent: .codex, asWorker: true)
        let mine = try coordinator.newSession(cwd: cwdB.path, agent: .codex)
        coordinator.stopSession(worker.id)
        coordinator.stopSession(mine.id)

        XCTAssertEqual(coordinator.restorables.map(\.linkcId), [mine.id])
        XCTAssertNil(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id })
    }

    /// A relaunch brings back one session per conversation: of two entries on one Claude id the
    /// last comes back and the other goes to Earlier; an id-less Claude entry in the same folder
    /// goes to Earlier too; a worker with no task is dropped.
    func testARelaunchBringsBackOneSessionPerConversation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-relaunch-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let cwdW = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cwdW, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: cwd)
            try? FileManager.default.removeItem(at: cwdW)
        }
        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "A", claudeSessionId: "c1", cwd: cwd.path, title: "p", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(linkcId: "B", claudeSessionId: "c1", cwd: cwd.path, title: "p", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(linkcId: "C", claudeSessionId: nil, cwd: cwd.path, title: "p", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(linkcId: "W", cwd: cwdW.path, title: "w", agentKind: .codex,
                                      wasActiveOnQuit: true, isWorker: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.store.sessions.map(\.id), ["B"])
        XCTAssertEqual(Set(coordinator.restorables.map(\.linkcId)), ["A", "C"])
        XCTAssertNil(WorkspaceManifest(directory: dir).entries.first { $0.linkcId == "W" })
    }

    /// A relaunch used to pass `select: true` for every entry, workers included, so a worker
    /// could land on screen without `focusSession` ever adopting it. Only the user's own entries
    /// go on screen at relaunch; a worker stays off it until the user actually opens it.
    func testARelaunchedWorkerHoldingATaskIsNotSelected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-relaunch-worker-select-\(UUID().uuidString)")
        let mine = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: mine)
            try? FileManager.default.removeItem(at: ws)
        }

        let inbox = InboxStore(workspaceRoot: ws.path)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "held", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "W")

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "U", claudeSessionId: "c1", cwd: mine.path, title: "u", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(
            linkcId: "W", cwd: ws.path, title: "w", agentKind: .codex, wasActiveOnQuit: true, isWorker: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertNotNil(coordinator.store.session(id: "W"), "the held worker must come back live")
        XCTAssertNotEqual(coordinator.terminals.selectedId, "W", "a relaunch must not put an unadopted worker on screen")
    }

    /// Wiring check: a previous review deleted three wiring points at once — `workersHoldingOpenTasks`
    /// always answering "nothing held", `restoreActiveSessions` always relaunching `asWorker: false`,
    /// and the idle-worker phase missing from the relay tick — and every test in the affected
    /// classes stayed green. This one fails if either of the first two regress: a worker whose
    /// workspace inbox holds an open, delivered task must come back live and still marked a worker.
    func testARelaunchedWorkerHoldingATaskComesBackAsAWorker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-relaunch-worker-wiring-\(UUID().uuidString)")
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }

        let inbox = InboxStore(workspaceRoot: ws.path)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "held", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "W")

        WorkspaceManifest(directory: dir).upsert(RestorableSession(
            linkcId: "W", cwd: ws.path, title: "w", agentKind: .codex, wasActiveOnQuit: true, isWorker: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertEqual(coordinator.store.session(id: "W")?.isWorker, true, "a worker holding a task must relaunch marked as one")
    }

    /// The save made before quitting keeps a worker marked as one — the relaunch reads it.
    func testTheSaveBeforeQuittingKeepsAWorkerMarked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-worker-save-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        let worker = try coordinator.newSession(cwd: cwd.path, agent: .codex, asWorker: true)
        defer { coordinator.stopSession(worker.id) }

        coordinator.prepareForShutdown()

        let entry = WorkspaceManifest(directory: dir).entries.first { $0.linkcId == worker.id }
        XCTAssertEqual(entry?.isWorker, true)
        XCTAssertEqual(entry?.wasActiveOnQuit, true)
    }

    /// `InboxStore.openTasks()` creates its workspace's `.linkc` folder if missing (its own
    /// bookkeeping needs somewhere to write). `workersHoldingOpenTasks` used to call it for every
    /// worker's folder before the relaunch loop checked `fileExists` on each entry's `cwd` — so a
    /// workspace deleted between quit and relaunch got silently recreated as an empty husk, and
    /// the user's own session there launched straight into it.
    func testARelaunchLeavesADeletedWorkspaceAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-relaunch-gone-\(UUID().uuidString)")
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let seed = WorkspaceManifest(directory: dir)
        seed.upsert(RestorableSession(linkcId: "U", claudeSessionId: "c1", cwd: ws.path, title: "u", wasActiveOnQuit: true))
        seed.upsert(RestorableSession(
            linkcId: "W", cwd: ws.path, title: "w", agentKind: .codex, wasActiveOnQuit: true, isWorker: true))
        try FileManager.default.removeItem(at: ws)

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertFalse(FileManager.default.fileExists(atPath: ws.path), "relaunch must not recreate a deleted workspace")
        XCTAssertNil(coordinator.store.session(id: "U"), "the user's session must not launch into a recreated folder")
    }

    /// A worker's relaunch can fail (bad executable, whatever `launch` throws). The old
    /// `if (try? launch(...)) == nil { manifest.upsert(r) }` put the entry straight back into the
    /// manifest regardless of `isWorker`, so a worker whose relaunch failed still showed up under
    /// Earlier — a task-carrier the user never opened, offered to them as if it were theirs. A
    /// failed worker relaunch must drop the entry instead; the user's own entries still upsert.
    func testAWorkerWhoseRelaunchFailsLeavesNothingUnderEarlier() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-worker-fail-\(UUID().uuidString)")
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }

        let inbox = InboxStore(workspaceRoot: ws.path)
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "held", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "W")

        WorkspaceManifest(directory: dir).upsert(RestorableSession(
            linkcId: "W", cwd: ws.path, title: "w", wasActiveOnQuit: true, isWorker: true))

        let coordinator = makeCoordinator(
            sink: RecordingSink(), claudePath: "/nonexistent/claude-\(UUID().uuidString)", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertNil(coordinator.store.session(id: "W"))
        XCTAssertFalse(coordinator.restorables.contains { $0.linkcId == "W" },
                        "a worker whose relaunch failed must not show under Earlier")
    }

    /// `restore(_:as:)` already only ever passes a captured claude id when the target agent is
    /// claude. `restoreActiveSessions` used to pass `r.claudeSessionId` through unconditionally —
    /// a leftover id on a non-claude entry (bad data, or an entry restored as a different agent)
    /// must not land on the relaunched session.
    func testARelaunchedNonClaudeSessionNeverCarriesAClaudeId() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-relaunch-nonclaude-id-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }

        WorkspaceManifest(directory: dir).upsert(RestorableSession(
            linkcId: "S", claudeSessionId: "leftover-claude-id", cwd: cwd.path, title: "s",
            agentKind: .shell, wasActiveOnQuit: true))

        let coordinator = makeCoordinator(sink: RecordingSink(), claudePath: "/bin/cat", settingsDir: dir, manifestDir: dir)
        coordinator.restoreActiveSessions()
        defer { coordinator.store.sessions.forEach { coordinator.stopSession($0.id) } }

        XCTAssertNil(coordinator.store.session(id: "S")?.claudeSessionId, "a non-claude session must never carry a claude id")
    }

    /// Posts one status-line report, tokened, to the coordinator's hook server and waits for its 200.
    private func postStatusLine(_ body: Data, to coordinator: AppCoordinator) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(coordinator.hookPort)/hook")!)
        request.httpMethod = "POST"
        request.setValue(HookServer.statusLineEvent, forHTTPHeaderField: "X-LinkC-Event")
        request.setValue(coordinator.hookToken, forHTTPHeaderField: "X-LinkC-Token")
        request.httpBody = body
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    /// A tokened status-line report from any Claude session becomes Claude's usage reading.
    func testAStatusLineReportBecomesClaudesUsage() async throws {
        let coordinator = makeCoordinator()
        try coordinator.start()
        defer { coordinator.shutdown() }
        XCTAssertNil(coordinator.claudeUsage, "no reading before any report")

        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000},"seven_day":{"used_percentage":92,"resets_at":1790017200}}}"#.utf8)
        try await postStatusLine(body, to: coordinator)

        let arrived = try await waitUntil { coordinator.claudeUsage?.windows.count == 2 }
        XCTAssertTrue(arrived, "the reading must reach the coordinator")
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "5h" }?.usedPercent, 66)
        let cached = try await cachedStatusLine()
        XCTAssertEqual(cached, body, "the report is cached where the test said, not in the user's folder")
    }

    private let cachedBody = #"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":41,"resets_at":1789980000},"seven_day":{"used_percentage":29,"resets_at":1790017200}}}"#

    /// After a restart the reading the last run cached is Claude's usage again at once, with the time it
    /// was cached as its age, so the overview has its row before any session replies.
    func testTheCachedStatusLineIsClaudesUsageAtStart() throws {
        let cachedAt = Date().addingTimeInterval(-600)
        try Data(cachedBody.utf8).write(to: statusLineCache)
        try FileManager.default.setAttributes([.modificationDate: cachedAt], ofItemAtPath: statusLineCache.path)
        let coordinator = makeCoordinator()
        XCTAssertNil(coordinator.claudeUsage, "nothing is read before the coordinator starts")

        try coordinator.start()
        defer { coordinator.shutdown() }

        XCTAssertEqual(coordinator.claudeUsage?.windows.map(\.label), ["5h", "7d"])
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "5h" }?.usedPercent, 41)
        let seen = try XCTUnwrap(coordinator.claudeUsage?.observedAt)
        XCTAssertEqual(seen.timeIntervalSince1970, cachedAt.timeIntervalSince1970, accuracy: 1,
                       "the cache's own time is the reading's time, so a stale one still reads stale")
    }

    /// No cache is the ordinary first run: no reading, and nothing the user need see.
    func testNoCachedStatusLineLeavesClaudesUsageEmptyAtStart() throws {
        let coordinator = makeCoordinator()
        try coordinator.start()
        defer { coordinator.shutdown() }
        XCTAssertNil(coordinator.claudeUsage)
    }

    /// A report that arrives after the start is newer than the cache, so it wins.
    func testAReportNewerThanTheCachedOneReplacesIt() async throws {
        try Data(cachedBody.utf8).write(to: statusLineCache)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)],
                                              ofItemAtPath: statusLineCache.path)
        let coordinator = makeCoordinator()
        try coordinator.start()
        defer { coordinator.shutdown() }
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "5h" }?.usedPercent, 41)

        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000}}}"#.utf8)
        try await postStatusLine(body, to: coordinator)

        let arrived = try await waitUntil { coordinator.claudeUsage?.windows.first?.usedPercent == 66 }
        XCTAssertTrue(arrived, "the newer report must replace the cached reading")
    }

    /// Claude's plan limits, as its status line reports them, go beside the projects.
    func testClaudesStatusLineLimitsArePublished() async throws {
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        let coordinator = makeCoordinator(knownProjectsFile: file)
        try coordinator.start()
        defer { coordinator.shutdown() }
        let resets = Int(Date().timeIntervalSince1970) + 7200
        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":\#(resets)}}}"#.utf8)
        try await postStatusLine(body, to: coordinator)
        let arrived = try await waitUntil { coordinator.claudeUsage?.windows.count == 1 }
        XCTAssertTrue(arrived, "the reading must reach the coordinator")

        await coordinator.runSweepTickForTests()

        let resetsAt = Date(timeIntervalSince1970: TimeInterval(resets)).formatted(.iso8601)
        XCTAssertEqual(try file.writtenLimits(), ["claude": [KnownLimit(label: "5h", percent: 66, resets: resetsAt)]])
    }

    /// The headless coordinator keeps its state under the workspace folder it is given, the
    /// status-line cache included: it must not reach the user's Application Support folder.
    func testAHeadlessCoordinatorCachesTheStatusLineUnderItsWorkspace() async throws {
        let workspace = tempDir.appendingPathComponent("headless")
        let coordinator = AppCoordinator(workspaceDir: workspace)
        try coordinator.start()
        defer { coordinator.shutdown() }

        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000}}}"#.utf8)
        try await postStatusLine(body, to: coordinator)

        let cache = workspace.appendingPathComponent("claude-status-line.json")
        let written = try await waitUntil { FileManager.default.fileExists(atPath: cache.path) }
        XCTAssertTrue(written, "the report must be cached under the workspace")
        XCTAssertEqual(try Data(contentsOf: cache), body)
    }

    /// The status file a launched session's command writes: `<settings folder>/status-lines/<id>.line`.
    private func statusFile(in settingsDir: URL, for session: Session) -> URL {
        settingsDir.appendingPathComponent("status-lines/\(session.id).line")
    }

    /// The command from the settings a launch composed.
    private func composedStatusLineCommand(in settingsDir: URL, for session: Session) throws -> String? {
        let file = settingsDir.appendingPathComponent("session-\(session.id).json")
        let composed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return (composed["statusLine"] as? [String: Any])?["command"] as? String
    }

    /// A launch with no status line of its own gets linkC's: a command that writes the session's own
    /// status file, which exists, empty, before the session starts.
    func testALaunchGetsLinkCsStatusLine() throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sl-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let coordinator = makeCoordinator(claudePath: "/bin/cat", settingsDir: settingsDir)

        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) }

        let file = statusFile(in: settingsDir, for: session)
        XCTAssertEqual(try composedStatusLineCommand(in: settingsDir, for: session),
                       SettingsComposer.statusLineCommand(writingTo: file))
        XCTAssertEqual(try Data(contentsOf: file), Data(), "the file must exist and be empty before the session starts")
        XCTAssertNil(coordinator.claudeUsage)
    }

    /// The whole path a status refresh takes: the exact command run through the shell with the CLI's
    /// JSON on stdin, the file it writes, the feed that watches it, and Claude's usage in the sidebar.
    func testAStatusRefreshRunThroughTheShellBecomesClaudesUsage() async throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sl-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let coordinator = makeCoordinator(claudePath: "/bin/cat", settingsDir: settingsDir)
        try coordinator.start()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) }
        let command = try XCTUnwrap(try composedStatusLineCommand(in: settingsDir, for: session))
        XCTAssertNil(coordinator.claudeUsage, "no reading before any refresh")

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", command]
        let input = Pipe()
        shell.standardInput = input
        try shell.run()
        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000},"seven_day":{"used_percentage":92,"resets_at":1790017200}}}"#.utf8)
        input.fileHandleForWriting.write(body + [0x0A])
        try input.fileHandleForWriting.close()
        shell.waitUntilExit()

        let arrived = try await waitUntil { coordinator.claudeUsage?.windows.count == 2 }
        XCTAssertTrue(arrived, "the reading must reach the coordinator through the file")
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "5h" }?.usedPercent, 66)
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "7d" }?.usedPercent, 92)
        let cached = try await cachedStatusLine()
        XCTAssertEqual(cached, body, "the report is cached where the test said, not in the user's folder")
    }

    /// The file follows the session: stopping it removes the file, and so does a launch that fails.
    func testAStatusFileGoesWhenItsSessionDoes() throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sl-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let coordinator = makeCoordinator(claudePath: "/bin/cat", settingsDir: settingsDir)
        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        let file = statusFile(in: settingsDir, for: session)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        coordinator.stopSession(session.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let failing = makeCoordinator(claudePath: "/nonexistent/claude-\(UUID().uuidString)", settingsDir: settingsDir)
        XCTAssertThrowsError(try failing.newSession(cwd: cwd.path, mode: .new))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: settingsDir.appendingPathComponent("status-lines").path)) ?? []
        XCTAssertTrue(left.isEmpty, "a failed launch must not orphan its status file: \(left)")
    }

    /// Status files an earlier run left behind belong to sessions that no longer exist.
    func testStartupSweepRemovesOrphanedStatusFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sweep-\(UUID().uuidString)")
        let statusDir = dir.appendingPathComponent("status-lines")
        try FileManager.default.createDirectory(at: statusDir, withIntermediateDirectories: true)
        let stale = statusDir.appendingPathComponent("gone.line")
        try Data("{}\n".utf8).write(to: stale)

        let coordinator = makeCoordinator(sink: RecordingSink(), settingsDir: dir, manifestDir: dir)
        try coordinator.start()
        defer { coordinator.shutdown() }

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    /// A project that runs its own status line keeps it, behind linkC's: the session's status file is
    /// still watched, so what the CLI reports reaches Claude's usage, and the project's command still
    /// prints the status row.
    func testAProjectsOwnStatusLineRunsBehindLinkCsAndClaudesUsageStillArrives() async throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sl-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let dotClaude = cwd.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        try Data(#"{"statusLine": {"type": "command", "command": "echo mine"}}"#.utf8)
            .write(to: dotClaude.appendingPathComponent("settings.local.json"))
        let coordinator = makeCoordinator(claudePath: "/bin/cat", settingsDir: settingsDir)
        try coordinator.start()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) }

        let command = try XCTUnwrap(try composedStatusLineCommand(in: settingsDir, for: session))
        XCTAssertTrue(command.hasPrefix(SettingsComposer.statusLineCommand(writingTo: statusFile(in: settingsDir, for: session))),
                      "linkC's writer comes first: \(command)")
        XCTAssertTrue(command.hasSuffix("{\necho mine\n}"), "then the project's own command: \(command)")
        XCTAssertEqual(try Data(contentsOf: statusFile(in: settingsDir, for: session)), Data(),
                       "the status file exists, empty, before the session starts")
        XCTAssertNil(coordinator.claudeUsage, "no reading before any refresh")

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", command]
        let input = Pipe(), output = Pipe()
        shell.standardInput = input
        shell.standardOutput = output
        try shell.run()
        let body = Data(#"{"session_id":"c1","rate_limits":{"five_hour":{"used_percentage":66,"resets_at":1789980000},"seven_day":{"used_percentage":92,"resets_at":1790017200}}}"#.utf8)
        input.fileHandleForWriting.write(body + [0x0A])
        try input.fileHandleForWriting.close()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()

        XCTAssertEqual(String(decoding: printed, as: UTF8.self), "mine\n", "the project's status line is what shows")
        let arrived = try await waitUntil { coordinator.claudeUsage?.windows.count == 2 }
        XCTAssertTrue(arrived, "the reading must reach the coordinator through the file, with the project's own status line")
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "5h" }?.usedPercent, 66)
        XCTAssertEqual(coordinator.claudeUsage?.windows.first { $0.label == "7d" }?.usedPercent, 92)
    }

    /// A status line with no command to run is a configuration error: the launch fails, saying which
    /// settings layer and which file hold it, rather than starting a session with a status line linkC guessed.
    func testALaunchWithACommandlessStatusLineFailsNamingItsLayerAndFile() throws {
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let dotClaude = cwd.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let broken = Data(#"{"statusLine": {"type": "command"}}"#.utf8)
        let coordinator = makeCoordinator(claudePath: "/bin/cat")

        // The session's folder is the canonical one (`/private/var/...`), so that is the folder named.
        let canonical = URL(fileURLWithPath: ProjectPath.canonical(cwd.path)).appendingPathComponent(".claude")
        for (name, layer) in [("settings.json", "project"), ("settings.local.json", "project local")] {
            try broken.write(to: dotClaude.appendingPathComponent(name))
            XCTAssertThrowsError(try coordinator.newSession(cwd: cwd.path, mode: .new), name) {
                XCTAssertEqual(
                    $0 as? LinkCError,
                    .parse("the \(layer) settings' statusLine has no command (\(canonical.appendingPathComponent(name).path))"), name)
            }
            try FileManager.default.removeItem(at: dotClaude.appendingPathComponent(name))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a failed launch leaves no session behind")
    }

    /// linkC never needed `.claude/settings.local.json` before and only consults it for a status
    /// line of the project's own to run behind linkC's, so a stray syntax error in that file must not
    /// block launching a session — it must be treated as if it defined no status line of its own.
    func testAMalformedLocalSettingsFileDoesNotBlockALaunch() throws {
        let settingsDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sl-\(UUID().uuidString)")
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-cwd-\(UUID().uuidString)")
        let dotClaude = cwd.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwd) }
        try Data(#"{ this is not valid JSON"#.utf8)
            .write(to: dotClaude.appendingPathComponent("settings.local.json"))
        let coordinator = makeCoordinator(claudePath: "/bin/cat", settingsDir: settingsDir)

        let session = try coordinator.newSession(cwd: cwd.path, mode: .new)
        defer { coordinator.stopSession(session.id) }

        let file = settingsDir.appendingPathComponent("session-\(session.id).json")
        let composed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let statusLine = try XCTUnwrap(composed["statusLine"] as? [String: Any])
        XCTAssertEqual(statusLine["command"] as? String,
                       SettingsComposer.statusLineCommand(writingTo: statusFile(in: settingsDir, for: session)))
    }
}

