import XCTest
import os
@testable import LinkCKit

/// A wall clock a test moves by hand, so a launch and a later lookup are seconds apart without sleeping.
private final class ControllableClock: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: Date())
    func advance(_ seconds: TimeInterval) { box.withLock { $0 = $0.addingTimeInterval(seconds) } }
    func now() -> Date { box.withLock { $0 } }
}

/// OpenCode sessions as linkC launches them, read back from a stand-in agent that records its
/// argv and environment.
@MainActor
final class AppCoordinatorOpenCodeTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-opencode-launch-\(UUID().uuidString)")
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

    /// The stand-in agent's path: it writes its argv to `argv-<LINKC_SESSION>` and the two
    /// variables an OpenCode terminal adds to `env-<LINKC_SESSION>`, then waits for input like a TUI.
    var stubAgent: URL { tempDir.appendingPathComponent("stub-opencode.sh") }

    func makeCoordinator(models: AgentModelSettings = .seeded, sink: NotificationSink = RecordingSink(),
                         conversations: OpenCodeConversationReader = .unavailable,
                         now: @escaping @MainActor @Sendable () -> Date = Date.init,
                         modelLists: @escaping @MainActor @Sendable () throws -> [AgentKind: AgentModelList] = TestModelLists.none) throws -> AppCoordinator {
        let script = "#!/bin/sh\n"
            + "printf '%s\\n' \"$@\" > \"$(dirname \"$0\")/argv-$LINKC_SESSION\"\n"
            + "printf 'OPENCODE_DISABLE_AUTOUPDATE=%s\\nOPENCODE_CONFIG_CONTENT=%s\\n' \"$OPENCODE_DISABLE_AUTOUPDATE\" \"$OPENCODE_CONFIG_CONTENT\" > \"$(dirname \"$0\")/env-$LINKC_SESSION\"\n"
            + "stty -echo 2>/dev/null\nprintf '\\033[?2004h'\nexec /bin/cat\n"
        try script.write(to: stubAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubAgent.path)
        let settingsDir = tempDir.appendingPathComponent("settings")
        let agent = stubAgent.path
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer(port: 0, statusLineCacheURL: tempDir.appendingPathComponent("status-line.json")),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: "/x/claude",
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("no-such-settings.json"),
            manifestDir: settingsDir,
            agentPathResolver: { _ in agent },
            modelSettings: { models },
            modelLists: modelLists,
            deliverySettle: 0,
            turnEndQuietPeriod: 0.0,
            now: now,
            kiloModels: { _ in [] },
            openCodeConversations: conversations,
            isWatching: { _ in false }
        )
    }

    /// The lines the stand-in wrote to `<name>-<session id>`, polled for up to five seconds until
    /// there are `count` of them.
    func launchedLines(_ name: String, of session: Session, count: Int) -> [String] {
        let file = tempDir.appendingPathComponent("\(name)-\(session.id)")
        var lines: [String] = []
        let deadline = Date().addingTimeInterval(5)
        while lines.count < count, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        return lines
    }

    /// The inline config the session's OpenCode was started with.
    func openCodeConfig(of session: Session) throws -> [String: Any] {
        let env = launchedLines("env", of: session, count: 2)
        XCTAssertEqual(env.first, "OPENCODE_DISABLE_AUTOUPDATE=1")
        let prefix = "OPENCODE_CONFIG_CONTENT="
        let line = try XCTUnwrap(env.last)
        XCTAssertTrue(line.hasPrefix(prefix), line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count).utf8)) as? [String: Any])
    }

    /// OpenCode would otherwise run on whatever it picks — for Jacob, possibly a local model — so even
    /// a session the user opens names its model: the default tier's. No tier was asked for, so none
    /// is recorded, and the session is never handed a delegated task.
    func testAnOpenCodeSessionOpenedWithNoTierRunsOnTheDefaultTiersModel() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new)

        XCTAssertEqual(session.agentKind, .opencode)
        XCTAssertEqual(session.model, "opencode/deepseek-v4.1-flash-free")
        XCTAssertNil(session.modelTier, "a tier the user never asked for must not make their session a task carrier")
        XCTAssertEqual(launchedLines("argv", of: session, count: 2), ["--standalone", "--auto"],
                       "no --model: OpenCode 2.2.5 refuses it; no --session: its free tier refuses a conversation created with one")
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, "opencode/deepseek-v4.1-flash-free")
    }

    /// A user-global `agent.build.model` beats the inline top-level `model` in OpenCode's TUI, so every
    /// agent that runs on the session's model is pinned to it.
    func testAnOpenCodeSessionPinsEveryAgentToTheSessionsModel() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .deep)

        let agents = try XCTUnwrap(try openCodeConfig(of: session)["agent"] as? [String: [String: Any]])
        XCTAssertEqual(Set(agents.keys), Set(AgentDescriptor.openCodeAgents))
        for (name, settings) in agents {
            XCTAssertEqual(settings["model"] as? String, "opencode/nemotron-3.5-super-vl-free", "agent \(name)")
        }
    }

    func testAnOpenCodeSessionOnATierRunsOnThatTiersModel() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .deep)

        XCTAssertEqual(session.model, "opencode/nemotron-3.5-super-vl-free")
        XCTAssertEqual(session.modelTier, .deep)
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, "opencode/nemotron-3.5-super-vl-free")
    }

    func testAnOpenCodeTerminalHasLinkCsToolsInline() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new)

        let entry = try XCTUnwrap((try openCodeConfig(of: session)["mcp"] as? [String: Any])?["linkc-multiplier"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? [String], [MCPRegistrar.defaultBinaryPath()])
        XCTAssertEqual(entry["environment"] as? [String: String], ["LINKC_AGENT": "opencode"])
    }

    func testAnOpenCodeSessionWithNoModelForItsTierIsRefused() throws {
        var models = AgentModelSettings.seeded
        models.setModel("", for: .opencode, tier: .light)
        let coordinator = try makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains("no model configured for opencode tier light — set it in linkC settings"),
                          String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty, "a refused launch leaves no session behind")
    }

    // MARK: - OpenCode reopens its own conversation

    /// OpenCode's answers about its conversations, as a test sets them.
    final class FakeConversations: @unchecked Sendable {
        private let lock = NSLock()
        private var _models: [String: String] = [:]
        private var _newestFirst: [String] = []
        private var _created: [String: Date] = [:]
        private var _failure: String?
        private var _asked: [String] = []

        /// Conversation id → the model it last ran on. An id that is absent is one OpenCode does not have.
        var models: [String: String] {
            get { lock.lock(); defer { lock.unlock() }; return _models }
            set { lock.lock(); _models = newValue; lock.unlock() }
        }
        /// The folder's conversations, newest first.
        var newestFirst: [String] {
            get { lock.lock(); defer { lock.unlock() }; return _newestFirst }
            set { lock.lock(); _newestFirst = newValue; lock.unlock() }
        }
        /// Conversation id → when OpenCode made it. One that is absent was made long before any launch.
        var created: [String: Date] {
            get { lock.lock(); defer { lock.unlock() }; return _created }
            set { lock.lock(); _created = newValue; lock.unlock() }
        }
        /// When set, OpenCode cannot answer, for this reason.
        var failure: String? {
            get { lock.lock(); defer { lock.unlock() }; return _failure }
            set { lock.lock(); _failure = newValue; lock.unlock() }
        }
        var asked: [String] { lock.lock(); defer { lock.unlock() }; return _asked }

        private func answer<T>(_ question: String, _ value: () -> T) throws -> T {
            lock.lock(); defer { lock.unlock() }
            _asked.append(question)
            if let reason = _failure { throw LinkCError.process(reason) }
            return value()
        }

        var reader: OpenCodeConversationReader {
            OpenCodeConversationReader(
                model: { id, _ in try self.answer("export \(id)") { self._models[id] } },
                conversations: { _ in
                    try self.answer("list") {
                        self._newestFirst.map { OpenCodeConversation(id: $0, created: self._created[$0] ?? .distantPast) }
                    }
                })
        }
    }

    private let freeModel = "opencode/deepseek-v4.1-flash-free"

    /// The manifest of a linkC that quit with an OpenCode session live in `tempDir`.
    private func seedOpenCodeEntry(id: String = "OC1", conversation: String? = nil, worker: Bool = false) {
        WorkspaceManifest(directory: tempDir.appendingPathComponent("settings"))
            .upsert(RestorableSession(linkcId: id, claudeSessionId: conversation, cwd: tempDir.path, title: "proj",
                                      agentKind: .opencode, wasActiveOnQuit: true, isWorker: worker))
    }

    private func card(conversation: String? = nil) -> RestorableSession {
        RestorableSession(linkcId: "OC-old", claudeSessionId: conversation, cwd: tempDir.path, title: "proj",
                          agentKind: .opencode, wasActiveOnQuit: false, endedAt: Date())
    }

    /// The conversation the session's OpenCode was started on: the id after `--session`, or nil when
    /// it was started with no `--session`, as a new conversation is.
    private func openedConversation(_ session: Session, file: StaticString = #filePath, line: UInt = #line) -> String? {
        let argv = launchedLines("argv", of: session, count: 2)
        XCTAssertEqual(Array(argv.prefix(2)), ["--standalone", "--auto"], file: file, line: line)
        guard argv.count > 2 else { return nil }
        XCTAssertEqual(Array(argv[2...].prefix(1)), ["--session"], file: file, line: line)
        XCTAssertEqual(argv.count, 4, "--session names one conversation", file: file, line: line)
        return argv.last
    }

    private func newConversationNotices(_ sink: RecordingSink) -> [String] {
        sink.deliveries.filter { $0.title == "linkC: OpenCode started a new conversation" }.map(\.body)
    }

    /// OpenCode's free tier refuses a conversation created through `--session <id>`: a new conversation is
    /// started with no `--session`, so OpenCode names it, and linkC knows no id until it learns it.
    func testANewOpenCodeSessionStartsWithNoConversationId() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new)

        XCTAssertNil(openedConversation(session))
        XCTAssertNil(session.claudeSessionId)
        let entry = WorkspaceManifest(directory: tempDir.appendingPathComponent("settings")).entries.first { $0.linkcId == session.id }
        XCTAssertNotNil(entry)
        XCTAssertNil(entry?.claudeSessionId)
    }

    func testARelaunchReopensTheSessionsOwnConversationOnItsFreeModel() throws {
        seedOpenCodeEntry(conversation: "ses_linkcmine")
        let fake = FakeConversations()
        fake.models = ["ses_linkcmine": freeModel]
        let sink = RecordingSink()
        let coordinator = try makeCoordinator(sink: sink, conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "OC1"))
        XCTAssertEqual(openedConversation(session), "ses_linkcmine")
        XCTAssertEqual(session.claudeSessionId, "ses_linkcmine")
        XCTAssertEqual(session.model, freeModel, "the conversation keeps its own model")
        XCTAssertNil(session.modelTier)
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, freeModel)
        XCTAssertEqual(fake.asked, ["export ses_linkcmine"])
        XCTAssertEqual(newConversationNotices(sink), [])
    }

    func testRestoringAnOpenCodeCardReopensItsConversation() throws {
        let fake = FakeConversations()
        fake.models = ["ses_linkcmine": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        let session = try coordinator.restore(card(conversation: "ses_linkcmine"))

        XCTAssertEqual(openedConversation(session), "ses_linkcmine")
        XCTAssertTrue(coordinator.restorables.isEmpty)
    }

    /// OpenCode would reopen a conversation on the model it last ran on, ahead of linkC's pin. One the
    /// user moved to a paid model is therefore not reopened, and the user is told why.
    func testAConversationOnAPaidModelIsNotReopened() throws {
        seedOpenCodeEntry(conversation: "ses_linkcpaid")
        let fake = FakeConversations()
        fake.models = ["ses_linkcpaid": "anthropic/claude-opus-4"]
        let sink = RecordingSink()
        let coordinator = try makeCoordinator(sink: sink, conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "OC1"))
        XCTAssertNil(openedConversation(session), "a new conversation, not the paid one")
        XCTAssertNil(session.claudeSessionId)
        XCTAssertEqual(session.model, "opencode/deepseek-v4.1-flash-free")
        XCTAssertEqual(newConversationNotices(sink),
                       ["proj: its last conversation ran on anthropic/claude-opus-4, which is not free, so OpenCode started a new one."])
    }

    /// A conversation OpenCode has not saved never got a message, so there is nothing to reopen: `--session` with
    /// its id would create it, which the free tier refuses. It starts as a new conversation, with no notice.
    func testAConversationOpenCodeHasNotSavedStartsAsANewOne() throws {
        seedOpenCodeEntry(conversation: "ses_linkcempty")
        let sink = RecordingSink()
        let coordinator = try makeCoordinator(sink: sink, conversations: FakeConversations().reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "OC1"))
        XCTAssertNil(openedConversation(session))
        XCTAssertNil(session.claudeSessionId)
        XCTAssertEqual(session.model, "opencode/deepseek-v4.1-flash-free")
        XCTAssertEqual(newConversationNotices(sink), [])
    }

    /// When OpenCode cannot say which model a conversation ran on, linkC does not guess: the entry
    /// stays under Earlier and OpenCode never starts.
    func testARelaunchWhoseLookupFailsStaysUnderEarlier() throws {
        seedOpenCodeEntry(conversation: "ses_linkcmine")
        let fake = FakeConversations()
        fake.failure = "database is locked"
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        XCTAssertNil(coordinator.store.session(id: "OC1"))
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), ["OC1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("argv-OC1").path))
    }

    func testRestoringACardWhoseLookupFailsSaysWhy() throws {
        let fake = FakeConversations()
        fake.failure = "database is locked"
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.restore(card(conversation: "ses_linkcmine"))) { error in
            XCTAssertTrue(String(describing: error).contains("database is locked"), String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
    }

    /// Two sessions never share a conversation.
    func testRestoringACardWhoseConversationIsAlreadyOpenIsRefused() throws {
        let fake = FakeConversations()
        fake.models = ["ses_linkcmine": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }
        _ = try coordinator.restore(card(conversation: "ses_linkcmine"))

        XCTAssertThrowsError(try coordinator.restore(card(conversation: "ses_linkcmine")))
        XCTAssertEqual(coordinator.store.sessions.count, 1)
    }

    /// Sessions saved before linkC named its conversations continue the folder's newest one.
    func testAnEntryWithNoConversationIdContinuesTheFoldersNewest() throws {
        seedOpenCodeEntry()
        let fake = FakeConversations()
        fake.newestFirst = ["ses_new", "ses_old"]
        fake.models = ["ses_new": freeModel, "ses_old": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "OC1"))
        XCTAssertEqual(openedConversation(session), "ses_new")
        XCTAssertEqual(session.claudeSessionId, "ses_new")
    }

    /// An entry saved before linkC named conversations never takes the one another entry reopens.
    func testAnEntryWithNoIdLeavesTheConversationAnotherEntryReopens() throws {
        seedOpenCodeEntry(id: "OLD")
        seedOpenCodeEntry(id: "NEW", conversation: "ses_new")
        let fake = FakeConversations()
        fake.newestFirst = ["ses_new", "ses_old"]
        fake.models = ["ses_new": freeModel, "ses_old": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        XCTAssertEqual(openedConversation(try XCTUnwrap(coordinator.store.session(id: "OLD"))), "ses_old")
        XCTAssertEqual(openedConversation(try XCTUnwrap(coordinator.store.session(id: "NEW"))), "ses_new")
    }

    /// Continue last… continues the folder's newest conversation that no session has open.
    func testContinuingSkipsAConversationAlreadyOpen() throws {
        let fake = FakeConversations()
        fake.newestFirst = ["ses_new", "ses_old"]
        fake.models = ["ses_new": freeModel, "ses_old": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        let first = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .continueLast)
        let second = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .continueLast)

        XCTAssertEqual(openedConversation(first), "ses_new")
        XCTAssertEqual(openedConversation(second), "ses_old")
        XCTAssertNil(first.modelTier, "a tier the user never asked for must not make their session a task carrier")
    }

    func testResumingOpenCodeContinuesTheFoldersNewest() throws {
        let fake = FakeConversations()
        fake.newestFirst = ["ses_new"]
        fake.models = ["ses_new": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .resume)

        XCTAssertEqual(openedConversation(session), "ses_new")
    }

    func testContinuingAFolderWithNoConversationStartsANewOne() throws {
        let sink = RecordingSink()
        let coordinator = try makeCoordinator(sink: sink, conversations: FakeConversations().reader)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .continueLast)

        XCTAssertNil(openedConversation(session))
        XCTAssertNil(session.claudeSessionId)
        XCTAssertEqual(session.model, "opencode/deepseek-v4.1-flash-free")
        XCTAssertEqual(newConversationNotices(sink),
                       ["\(tempDir.lastPathComponent): OpenCode has no earlier conversation here, so it started a new one."])
    }

    /// A paid default model must not slip in through a restore: the entry stays under Earlier, and
    /// OpenCode never starts.
    func testARestoreWhoseDefaultModelIsNotFreeStaysUnderEarlier() throws {
        seedOpenCodeEntry()
        var models = AgentModelSettings.seeded
        models.setModel("anthropic/claude-opus-4", for: .opencode, tier: .light)
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(models: models, conversations: fake.reader)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        XCTAssertEqual(fake.asked, ["list"], "the restore got as far as the model check")
        XCTAssertNil(coordinator.store.session(id: "OC1"))
        XCTAssertEqual(coordinator.restorables.map(\.linkcId), ["OC1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("argv-OC1").path))
    }

    /// An OpenCode conversation id means nothing to another agent.
    func testRestoringAnOpenCodeCardAsCodexPassesNoConversation() throws {
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader)
        defer { coordinator.shutdown() }

        let session = try coordinator.restore(card(conversation: "ses_linkcmine"), as: .codex)

        let expected = AgentDescriptor.arguments(for: .codex, mode: .continueLast, sessionId: session.id)
        XCTAssertEqual(launchedLines("argv", of: session, count: expected.count), expected)
        XCTAssertNil(session.claudeSessionId)
        XCTAssertEqual(fake.asked, [])
    }

    /// Other agents keep their own continue and restore.
    func testRestoringACodexSessionStillResumesItsLastConversation() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let card = RestorableSession(linkcId: "CX-old", cwd: tempDir.path, title: "proj", agentKind: .codex,
                                     wasActiveOnQuit: false, endedAt: Date())

        let session = try coordinator.restore(card)

        let expected = AgentDescriptor.arguments(for: .codex, mode: .continueLast, sessionId: session.id)
        XCTAssertEqual(Array(expected.suffix(2)), ["resume", "--last"])
        XCTAssertEqual(launchedLines("argv", of: session, count: expected.count), expected)
    }

    func testOnlyAnOpenCodeTerminalGetsOpenCodesVariables() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["OPENCODE_CONFIG_CONTENT"] != nil
                      || ProcessInfo.processInfo.environment["OPENCODE_DISABLE_AUTOUPDATE"] != nil, "run from inside OpenCode")
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)

        XCTAssertEqual(launchedLines("env", of: session, count: 2),
                       ["OPENCODE_DISABLE_AUTOUPDATE=", "OPENCODE_CONFIG_CONTENT="])
    }

    /// Only the production init wires a live model-list refresher: one here would read the real
    /// model-list cache and run the real `opencode`.
    func testACoordinatorGivenNoRefresherHasNone() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        XCTAssertNil(coordinator.modelListRefresher)
    }

    func testOpenCodeTierSubstitutesWithMatchingGoFreeModelWhenGoConnected() throws {
        let openCodeModels = AgentModelList(
            models: [
                ListedModel(id: "opencode-go/hy4-flash-free", name: "Hy4 Flash Free"),
                ListedModel(id: "opencode-go/beam-free", name: "Beam Free"),
                ListedModel(id: "opencode/hy4-flash-free", name: "Hy4 Flash Free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode/hy4-flash-free", for: .opencode, tier: .standard)

        let coordinator = try makeCoordinator(
            models: settings,
            modelLists: { [.opencode: openCodeModels] }
        )
        defer { coordinator.shutdown() }

        XCTAssertEqual(coordinator.resolvedModel(for: .opencode, tier: .standard), "opencode-go/hy4-flash-free")

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .standard)
        XCTAssertEqual(session.model, "opencode-go/hy4-flash-free")
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, "opencode-go/hy4-flash-free")
    }

    /// Lists that cannot be read say nothing about Go, so the tier's own free model runs; Settings >
    /// Models shows why the lists could not be read.
    func testATierRunsOnItsOwnModelWhenTheModelListsCannotBeRead() throws {
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode/hy4-flash-free", for: .opencode, tier: .standard)
        let coordinator = try makeCoordinator(
            models: settings,
            modelLists: { throw LinkCError.process("model-lists.json can't be read") })
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .standard)

        XCTAssertEqual(session.model, "opencode/hy4-flash-free")
    }

    /// Go has no `-free` copy of DeepSeek — its pool carries the same model without the suffix, which
    /// the subscription covers. A tier left on the anonymous free spelling runs on Go's copy, whose
    /// pool is capped apart from the anonymous one. This is the case a linkC session sat in when it
    /// hit "You've used today's free messages" with Go connected.
    func testOpenCodeTierSubstitutesWithTheGoModelWhenGoHasNoFreeCopy() throws {
        let openCodeModels = AgentModelList(
            models: [
                ListedModel(id: "opencode-go/deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash"),
                ListedModel(id: "opencode/deepseek-v4.1-flash-free", name: "DeepSeek V4.1 Flash Free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode/deepseek-v4.1-flash-free", for: .opencode, tier: .light)

        let coordinator = try makeCoordinator(
            models: settings,
            modelLists: { [.opencode: openCodeModels] }
        )
        defer { coordinator.shutdown() }

        XCTAssertEqual(coordinator.resolvedModel(for: .opencode, tier: .light), "opencode-go/deepseek-v4.1-flash")

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .light)
        XCTAssertEqual(session.model, "opencode-go/deepseek-v4.1-flash")
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, "opencode-go/deepseek-v4.1-flash")
    }

    func testOpenCodeTierKeepsAGoModelAsIs() throws {
        let openCodeModels = AgentModelList(
            models: [
                ListedModel(id: "opencode-go/hy4-flash-free", name: "Hy4 Flash Free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode-go/hy4-flash-free", for: .opencode, tier: .standard)

        let coordinator = try makeCoordinator(
            models: settings,
            modelLists: { [.opencode: openCodeModels] }
        )
        defer { coordinator.shutdown() }

        XCTAssertEqual(coordinator.resolvedModel(for: .opencode, tier: .standard), "opencode-go/hy4-flash-free")

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .standard)
        XCTAssertEqual(session.model, "opencode-go/hy4-flash-free")
        XCTAssertEqual(try openCodeConfig(of: session)["model"] as? String, "opencode-go/hy4-flash-free")
    }

    func testOpenCodeTierDoesNotSubstituteWhenGoNotConnectedOrModelNotListed() throws {
        let openCodeModelsWithoutGo = AgentModelList(
            models: [
                ListedModel(id: "opencode/hy4-flash-free", name: "Hy4 Flash Free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode/hy4-flash-free", for: .opencode, tier: .standard)

        let coordinator1 = try makeCoordinator(
            models: settings,
            modelLists: { [.opencode: openCodeModelsWithoutGo] }
        )
        defer { coordinator1.shutdown() }

        XCTAssertEqual(coordinator1.resolvedModel(for: .opencode, tier: .standard), "opencode/hy4-flash-free")

        let session1 = try coordinator1.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .standard)
        XCTAssertEqual(session1.model, "opencode/hy4-flash-free")
        XCTAssertEqual(try openCodeConfig(of: session1)["model"] as? String, "opencode/hy4-flash-free")

        // Also test when Go is connected, but the model has no matching go counterpart
        let openCodeModelsWithOtherGo = AgentModelList(
            models: [
                ListedModel(id: "opencode-go/beam-free", name: "Beam Free"),
                ListedModel(id: "opencode/flint-40b-free", name: "Flint 40B Free")
            ],
            fetchedAt: Date(),
            error: nil
        )
        var settings2 = AgentModelSettings.seeded
        settings2.setModel("opencode/flint-40b-free", for: .opencode, tier: .standard)

        let coordinator2 = try makeCoordinator(
            models: settings2,
            modelLists: { [.opencode: openCodeModelsWithOtherGo] }
        )
        defer { coordinator2.shutdown() }

        XCTAssertEqual(coordinator2.resolvedModel(for: .opencode, tier: .standard), "opencode/flint-40b-free")

        let session2 = try coordinator2.newSession(cwd: tempDir.path, agent: .opencode, mode: .new, tier: .standard)
        XCTAssertEqual(session2.model, "opencode/flint-40b-free")
    }

    // MARK: - Learning the id OpenCode gave a new conversation

    /// A new OpenCode session, started on the clock's now. The clock then moves on, and the fake's
    /// conversations made from here on are `clock.now()`.
    private func newSession(_ coordinator: AppCoordinator, clock: ControllableClock,
                            mode: LaunchMode = .new) throws -> Session {
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .opencode, mode: mode)
        clock.advance(5)
        return session
    }

    /// The user's first message: OpenCode is working on it.
    private func sendFirstMessage(to session: Session, in coordinator: AppCoordinator) {
        coordinator.store.updateState(id: session.id, to: .working)
    }

    private func learn(in coordinator: AppCoordinator) async {
        coordinator.learnOpenCodeConversations()
        await coordinator.settleOpenCodeLookupsForTests()
    }

    private func manifestId(of session: Session) -> String? {
        WorkspaceManifest(directory: tempDir.appendingPathComponent("settings")).entries
            .first { $0.linkcId == session.id }?.claudeSessionId
    }

    /// OpenCode has no conversation until the first message, so nothing is asked before it.
    func testNothingIsAskedBeforeTheFirstMessage() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        fake.newestFirst = ["ses_mine"]
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        fake.created = ["ses_mine": clock.now()]

        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, [])
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId)
    }

    /// The conversation OpenCode made after the launch, which no session or card holds, is the session's.
    func testTheIdOpenCodeGaveANewConversationIsLearnedAfterItsFirstMessage() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        fake.newestFirst = ["ses_mine", "ses_older"]
        fake.created = ["ses_mine": clock.now()]
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)

        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "ses_mine")
        XCTAssertEqual(manifestId(of: session), "ses_mine", "the manifest keeps the id for the next restore")
        await learn(in: coordinator)
        XCTAssertEqual(fake.asked, ["list"], "once learned, OpenCode is not asked again")
    }

    /// The same also holds for a continue that found nothing to reopen: it opens a new conversation too.
    func testAContinueThatOpensANewConversationLearnsItsIdToo() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock, mode: .continueLast)
        XCTAssertNil(openedConversation(session))
        fake.newestFirst = ["ses_mine"]
        fake.created = ["ses_mine": clock.now()]
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)

        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "ses_mine")
    }

    func testAConversationFromBeforeTheLaunchIsNotTheNewOne() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let launched = clock.now()
        let session = try newSession(coordinator, clock: clock)
        fake.newestFirst = ["ses_before"]
        fake.created = ["ses_before": launched.addingTimeInterval(-60)]
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, ["list"])
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId)
    }

    /// A conversation another session or card holds is that one's, however new it is.
    func testAConversationAnotherSessionOrCardHoldsIsNotTheNewOne() async throws {
        seedOpenCodeEntry(id: "CARD", conversation: "ses_card")
        let clock = ControllableClock()
        let fake = FakeConversations()
        fake.models = ["ses_open": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        _ = try coordinator.restore(card(conversation: "ses_open"))
        let session = try newSession(coordinator, clock: clock)
        fake.newestFirst = ["ses_card", "ses_open", "ses_mine"]
        fake.created = ["ses_card": clock.now(), "ses_open": clock.now(), "ses_mine": clock.now()]
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)

        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "ses_mine")
    }

    /// Two OpenCode sessions started in one folder at once cannot be told apart: no guess, and no asking again.
    func testTwoNewConversationsAreNotGuessedBetween() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        fake.newestFirst = ["ses_b", "ses_a"]
        fake.created = ["ses_a": clock.now(), "ses_b": clock.now()]
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)
        clock.advance(AppCoordinator.openCodeLookupRetry)
        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, ["list"])
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId)
        XCTAssertNil(manifestId(of: session))
    }

    /// A listing that fails is not an answer: the id stays unknown, and OpenCode is asked again a little later.
    func testAFailedListingIsTriedAgainLater() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        fake.failure = "database is locked"
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)
        await learn(in: coordinator)
        XCTAssertEqual(fake.asked, ["list"], "not asked again within the retry interval")
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId)

        fake.failure = nil
        fake.newestFirst = ["ses_mine"]
        fake.created = ["ses_mine": clock.now()]
        clock.advance(AppCoordinator.openCodeLookupRetry)
        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, ["list", "list"])
        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "ses_mine")
    }

    /// A conversation that never shows up is not waited for forever.
    func testItStopsAskingWhenNoNewConversationEverShowsUp() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        sendFirstMessage(to: session, in: coordinator)

        for _ in 0..<(AppCoordinator.openCodeLookupLimit + 3) {
            await learn(in: coordinator)
            clock.advance(AppCoordinator.openCodeLookupRetry)
        }

        XCTAssertEqual(fake.asked.count, AppCoordinator.openCodeLookupLimit)
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId)
    }

    /// A reopened conversation already has its id.
    func testAReopenedConversationNeedsNoLookup() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        fake.models = ["ses_mine": freeModel]
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try coordinator.restore(card(conversation: "ses_mine"))
        sendFirstMessage(to: session, in: coordinator)

        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, ["export ses_mine"])
    }

    func testASessionThatEndedIsNotLookedFor() async throws {
        let clock = ControllableClock()
        let fake = FakeConversations()
        let coordinator = try makeCoordinator(conversations: fake.reader, now: { clock.now() })
        defer { coordinator.shutdown() }
        let session = try newSession(coordinator, clock: clock)
        sendFirstMessage(to: session, in: coordinator)
        coordinator.cleanup(sessionId: session.id, end: .reportedEnded)

        await learn(in: coordinator)

        XCTAssertEqual(fake.asked, [])
    }
}
