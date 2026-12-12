import XCTest
@testable import LinkCKit

/// dsh sessions as linkC launches them, read back from a stand-in `linkc-cli` that records its argv and the
/// variable that points the chat at its session-id file. Nothing here runs dsh or `linkc-cli`.
@MainActor
final class AppCoordinatorDshTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!
    private var sessionFiles: URL { tempDir.appendingPathComponent("settings/dsh-sessions") }
    private let standard = "nvidia/nemotron-3.5-super-vl:free"

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-dsh-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    /// Named exactly as the bundled CLI: linkC runs nothing else in a dsh terminal.
    private var stubAgent: URL { tempDir.appendingPathComponent("linkc-cli") }

    /// The stand-in records its argv and the session-file variable beside itself, then waits.
    private func writeStub() throws {
        let script = "#!/bin/sh\n"
            + "d=\"$(dirname \"$0\")\"\n"
            + "printf '%s\\n' \"$@\" > \"$d/argv-$LINKC_SESSION\"\n"
            + "printf '%s\\n' \"$LINKC_DSH_SESSION_FILE\" > \"$d/env-$LINKC_SESSION\"\n"
            + "stty -echo 2>/dev/null\nexec /bin/cat\n"
        try script.write(to: stubAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubAgent.path)
    }

    /// `agentPath`, when given, is what the coordinator finds for every agent instead of the stand-in.
    private func makeCoordinator(models: AgentModelSettings = .seeded, agentPath: String? = nil) throws -> AppCoordinator {
        try writeStub()
        let settingsDir = tempDir.appendingPathComponent("settings")
        let agent = agentPath ?? stubAgent.path
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer(port: 0, statusLineCacheURL: tempDir.appendingPathComponent("status-line.json")),
            notifications: NotificationManager(sink: RecordingNotificationSink(), now: { Date() }),
            claudePath: "/x/claude",
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("no-such-settings.json"),
            manifestDir: settingsDir,
            agentPathResolver: { _ in agent },
            modelSettings: { models },
            modelLists: TestModelLists.none,
            deliverySettle: 0,
            turnEndQuietPeriod: 0.0,
            isWatching: { _ in false }
        )
    }

    private final class RecordingNotificationSink: NotificationSink, @unchecked Sendable {
        func deliver(id: String, title: String, body: String) {}
    }

    /// The lines the stand-in wrote to `<name>-<session id>`, polled for up to five seconds.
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

    private func manifestEntry(_ id: String) -> RestorableSession? {
        WorkspaceManifest(directory: tempDir.appendingPathComponent("settings")).entries.first { $0.linkcId == id }
    }

    private func seedEntry(id: String = "D1", conversation: String? = nil, worker: Bool = false) {
        WorkspaceManifest(directory: tempDir.appendingPathComponent("settings"))
            .upsert(RestorableSession(linkcId: id, claudeSessionId: conversation, cwd: tempDir.path, title: "proj",
                                      agentKind: .dsh, wasActiveOnQuit: true, isWorker: worker))
    }

    // MARK: - Launch

    /// The terminal runs linkC's own chat; the model goes to it as `--model`, and its session-id file
    /// is named in its environment.
    func testANewDshSessionRunsTheChatOnTheDefaultTiersFreeModel() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)

        XCTAssertEqual(session.agentKind, .dsh)
        XCTAssertEqual(session.model, standard)
        XCTAssertNil(session.modelTier, "a tier the user never asked for must not make their session a task carrier")
        XCTAssertNil(session.claudeSessionId, "dsh names the session when the first message runs")
        XCTAssertEqual(launchedLines("argv", of: session, count: 3), ["dsh", "--model", standard])
        XCTAssertEqual(launchedLines("env", of: session, count: 1), ["\(sessionFiles.path)/\(session.id).id"])
    }

    func testATierPinsItsModelAndIsRecorded() throws {
        var models = AgentModelSettings.seeded
        models.setModel("nvidia/nemotron-3-ultra-550b-a55b:free", for: .dsh, tier: .deep)
        let coordinator = try makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new, tier: .deep)

        XCTAssertEqual(session.model, "nvidia/nemotron-3-ultra-550b-a55b:free")
        XCTAssertEqual(session.modelTier, .deep)
        XCTAssertEqual(launchedLines("argv", of: session, count: 3), ["dsh", "--model", "nvidia/nemotron-3-ultra-550b-a55b:free"])
    }

    func testAnUnconfiguredDeepTierIsRefused() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new, tier: .deep)) { error in
            XCTAssertTrue(String(describing: error).contains("no model configured for dsh tier deep"), String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
    }

    func testAModelThatIsNotFreeIsRefusedAndNothingIsWritten() throws {
        var models = AgentModelSettings.seeded
        models.setModel("deepseek/deepseek-v4", for: .dsh, tier: .standard)
        let coordinator = try makeCoordinator(models: models)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains("deepseek/deepseek-v4 is not a free DeepSeek model"), String(describing: error))
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFiles.path))
    }

    func testOnlyADshTerminalIsPointedAtASessionFile() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        let session = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)

        XCTAssertFalse(launchedLines("argv", of: session, count: 1).isEmpty, "the stand-in ran")
        XCTAssertEqual(try String(contentsOf: tempDir.appendingPathComponent("env-\(session.id)"), encoding: .utf8), "\n",
                       "the variable is unset")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFiles.path))
    }

    // MARK: - Never linkC itself

    /// A copy of the stand-in at `linkC.app/Contents/MacOS/linkC`, and a link to `.../MacOS/linkc`: on a
    /// disk that ignores case the link opens `linkC`, which is how each dsh tab started a whole linkC.
    private func linkThatFoldsOntoTheApp() throws -> String {
        try writeStub()
        let macOS = tempDir.appendingPathComponent("linkC.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: stubAgent, to: macOS.appendingPathComponent("linkC"))
        let bin = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("linkc")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: macOS.appendingPathComponent("linkc").path)
        return link.path
    }

    /// Nothing the stand-in or its copy wrote: neither ran.
    private func nothingRan() -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        let macOS = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.appendingPathComponent("linkC.app/Contents/MacOS").path)) ?? []
        return !(names + macOS).contains { $0.hasPrefix("argv-") }
    }

    func testANewDshSessionRefusesALinkThatLeadsToTheApp() throws {
        let link = try linkThatFoldsOntoTheApp()
        let coordinator = try makeCoordinator(agentPath: link)
        defer { coordinator.shutdown() }

        XCTAssertThrowsError(try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)) { error in
            XCTAssertTrue(String(describing: error).contains("linkc-cli"), String(describing: error))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        XCTAssertTrue(nothingRan())
    }

    /// A relaunch restores every live session at start-up: a dsh one must not start linkC either.
    func testARelaunchRefusesALinkThatLeadsToTheApp() throws {
        seedEntry(conversation: "session-abc")
        let link = try linkThatFoldsOntoTheApp()
        let coordinator = try makeCoordinator(agentPath: link)
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(coordinator.store.session(id: "D1"))
        XCTAssertTrue(nothingRan())
    }

    func testRestoringACardRefusesALinkThatLeadsToTheApp() throws {
        let link = try linkThatFoldsOntoTheApp()
        let coordinator = try makeCoordinator(agentPath: link)
        defer { coordinator.shutdown() }
        let card = RestorableSession(linkcId: "D-old", claudeSessionId: "session-card", cwd: tempDir.path, title: "proj",
                                     agentKind: .dsh, wasActiveOnQuit: false, endedAt: Date())

        XCTAssertThrowsError(try coordinator.restore(card))

        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        XCTAssertTrue(nothingRan())
    }

    // MARK: - Restore and Continue

    func testARelaunchResumesTheDshSessionTheEntryRecorded() throws {
        seedEntry(conversation: "session-abc")
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "D1"))
        XCTAssertEqual(session.claudeSessionId, "session-abc")
        XCTAssertEqual(session.model, standard, "the chat runs every message on a free model, whatever the session ran on")
        XCTAssertEqual(launchedLines("argv", of: session, count: 5), ["dsh", "--model", standard, "--resume", "session-abc"])
    }

    func testAnEntryThatNeverRanAMessageOpensANewSession() throws {
        seedEntry(conversation: nil)
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }

        coordinator.restoreActiveSessions()

        let session = try XCTUnwrap(coordinator.store.session(id: "D1"))
        XCTAssertNil(session.claudeSessionId)
        XCTAssertEqual(launchedLines("argv", of: session, count: 3), ["dsh", "--model", standard])
    }

    func testRestoringACardResumesItsSession() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let card = RestorableSession(linkcId: "D-old", claudeSessionId: "session-card", cwd: tempDir.path, title: "proj",
                                     agentKind: .dsh, wasActiveOnQuit: false, endedAt: Date())

        let session = try coordinator.restore(card)

        XCTAssertEqual(launchedLines("argv", of: session, count: 5), ["dsh", "--model", standard, "--resume", "session-card"])
    }

    // MARK: - Learning the session id

    func testTheIdTheChatWritesBecomesTheSessionsConversation() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)

        coordinator.learnDshSessions()
        XCTAssertNil(coordinator.store.session(id: session.id)?.claudeSessionId, "nothing written yet")

        try "session-xyz".write(to: sessionFiles.appendingPathComponent("\(session.id).id"), atomically: true, encoding: .utf8)
        coordinator.learnDshSessions()

        XCTAssertEqual(coordinator.store.session(id: session.id)?.claudeSessionId, "session-xyz")
        XCTAssertEqual(manifestEntry(session.id)?.claudeSessionId, "session-xyz")
    }

    func testAChangedIdIsLearnedAgainAndOtherAgentsAreLeftAlone() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let dsh = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)
        let other = try coordinator.newSession(cwd: tempDir.path, agent: .codex, mode: .new)
        let file = sessionFiles.appendingPathComponent("\(dsh.id).id")
        try "session-1".write(to: file, atomically: true, encoding: .utf8)
        try "session-1".write(to: sessionFiles.appendingPathComponent("\(other.id).id"), atomically: true, encoding: .utf8)

        coordinator.learnDshSessions()
        try "session-2".write(to: file, atomically: true, encoding: .utf8)
        coordinator.learnDshSessions()

        XCTAssertEqual(coordinator.store.session(id: dsh.id)?.claudeSessionId, "session-2")
        XCTAssertNil(coordinator.store.session(id: other.id)?.claudeSessionId)
    }

    // MARK: - The end of a session

    /// The chat can exit between two sweeps: its id is read once more before the file goes, so the card
    /// it leaves can reopen the session.
    func testTheIdIsKeptOnTheCardWhenTheSessionEnds() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)
        let file = sessionFiles.appendingPathComponent("\(session.id).id")
        try "session-last".write(to: file, atomically: true, encoding: .utf8)

        coordinator.stopSession(session.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the file goes with the session")
        let card = try XCTUnwrap(manifestEntry(session.id))
        XCTAssertEqual(card.claudeSessionId, "session-last")
        XCTAssertNotNil(card.endedAt)
    }

    func testAWorkersSessionFileGoesWithItToo() throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.shutdown() }
        let session = try coordinator.newSession(cwd: tempDir.path, agent: .dsh, mode: .new)
        let file = sessionFiles.appendingPathComponent("\(session.id).id")
        try "session-w".write(to: file, atomically: true, encoding: .utf8)

        coordinator.cleanup(sessionId: session.id, end: .launchFailed)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
