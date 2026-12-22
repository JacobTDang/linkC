import XCTest
import os
@testable import LinkCKit

/// A Claude session is asking you something for as long as Claude's own status file says so, whichever of its
/// agents asks: a subagent can, while the main turn works on or is long over. The Claude here is a script; the
/// tests write its status file.
@MainActor
final class ClaudeQuestionTests: XCTestCase {
    nonisolated(unsafe) private var home: URL!
    private var coordinators: [AppCoordinator] = []
    private let sink = RecordingSink()

    private final class RecordingSink: NotificationSink, Sendable {
        private let posted = OSAllocatedUnfairLock<[String]>(initialState: [])
        var texts: [String] { posted.withLock { $0 } }
        func deliver(id: String, title: String, body: String) { posted.withLock { $0.append(body) } }
    }

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-question-\(UUID().uuidString)")
        for folder in ["project", ".claude/sessions"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let script = home.appendingPathComponent("claude.sh")
        try "#!/bin/sh\nexec /bin/cat\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    override func tearDown() async throws {
        for coordinator in coordinators {
            coordinator.store.sessions.forEach { coordinator.stopSession($0.id) }
            coordinator.shutdown()
        }
        coordinators = []
        try? FileManager.default.removeItem(at: home)
    }

    /// A launched session whose main turn is at work.
    private func working(watching: Bool = false) throws -> (AppCoordinator, String) {
        let coordinator = AppCoordinator(
            terminals: TerminalSessionManager(), hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: sink, now: { Date() }),
            claudePath: home.appendingPathComponent("claude.sh").path, settingsDir: home.appendingPathComponent("settings"),
            userSettingsURL: home.appendingPathComponent("user-settings.json"),
            manifestDir: home.appendingPathComponent("manifest"), userHome: home, modelSettings: { .seeded },
            modelLists: TestModelLists.none, isWatching: { _ in watching })
        coordinators.append(coordinator)
        let id = try coordinator.newSession(cwd: home.appendingPathComponent("project").path, select: false).id
        send(.userPromptSubmit, to: id, coordinator)
        XCTAssertEqual(coordinator.store.session(id: id)?.state, .working)
        return (coordinator, id)
    }

    private func send(_ kind: HookEventKind, to id: String, _ coordinator: AppCoordinator, agent: String? = nil) {
        coordinator.handle(HookEvent(kind: kind, linkcSessionId: id, claudeSessionId: "c1", cwd: nil, agentId: agent))
    }

    /// Claude writes `status`, and linkC takes its next look at the sessions.
    private func claude(_ status: String, for waitingFor: String? = nil, _ id: String, _ coordinator: AppCoordinator) throws {
        let pid = try XCTUnwrap(coordinator.terminals.session(id: id)?.processId)
        var fields: [String: Any] = ["pid": Int(pid), "status": status, "statusUpdatedAt": Date().timeIntervalSince1970 * 1000 + 1]
        fields["waitingFor"] = waitingFor
        try JSONSerialization.data(withJSONObject: fields)
            .write(to: home.appendingPathComponent(".claude/sessions/\(pid).json"), options: .atomic)
        coordinator.sampleAgentStates()
    }

    private func state(_ id: String, _ coordinator: AppCoordinator) -> SessionState? { coordinator.store.session(id: id)?.state }

    func testASubagentsQuestionNeedsYouWhileTheMainTurnWorks() throws {
        let (coordinator, id) = try working()
        try claude("busy", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .working)

        try claude("waiting", for: "permission prompt", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission)
        XCTAssertEqual(sink.texts.count, 1)
        XCTAssertEqual(sink.texts.first?.hasSuffix("needs permission"), true, "\(sink.texts)")
    }

    func testNothingElseInTheSessionClearsAQuestionThatIsStillOpen() throws {
        let (coordinator, id) = try working()
        try claude("waiting", for: "permission prompt", id, coordinator)

        send(.toolFinished, to: id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission, "the main turn's other command ended")
        send(.toolFinished, to: id, coordinator, agent: "agent-2")
        send(.userPromptSubmit, to: id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission, "a message from another session came in")
        send(.notificationPermission, to: id, coordinator)
        coordinator.sampleAgentStates()
        XCTAssertEqual(sink.texts.count, 1, "one question is one notification")
    }

    func testAnAnswerPutsTheSessionBackToWork() throws {
        let (coordinator, id) = try working()
        let turn = coordinator.store.session(id: id)?.turnStartedAt
        try claude("waiting", for: "permission prompt", id, coordinator)
        try claude("busy", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .working)
        XCTAssertEqual(coordinator.store.session(id: id)?.turnStartedAt, turn, "the turn went on")
    }

    func testAMainTurnThatEndsBehindAQuestionReadsAsFinishedOnceItIsAnswered() throws {
        let (coordinator, id) = try working()
        try claude("waiting", for: "permission prompt", id, coordinator)
        send(.stop, to: id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission)
        try claude("busy", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .finished, "only its subagents are still at work")
    }

    func testASubagentAsksAfterTheMainTurnEnded() throws {
        let (coordinator, id) = try working()
        send(.stop, to: id, coordinator)
        try claude("waiting", for: "permission prompt", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission)
        XCTAssertEqual(sink.texts.count, 2, "the end of the turn, then the question: \(sink.texts)")
        try claude("busy", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .finished)
        XCTAssertEqual(sink.texts.count, 2, "an answer is not news")
    }

    /// Esc at a question ends the turn, and no hook says so.
    func testAQuestionEscapedFromLeavesTheTurnOver() throws {
        let (coordinator, id) = try working()
        try claude("waiting", for: "permission prompt", id, coordinator)
        try claude("idle", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .finished)
    }

    func testAPickerYouOpenedIsNotAQuestion() throws {
        let (coordinator, id) = try working()
        try claude("waiting", for: "dialog open", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .working)
        XCTAssertEqual(sink.texts, [])
    }

    func testAQuestionInTheSessionYouAreWatchingIsShownWithoutANotification() throws {
        let (coordinator, id) = try working(watching: true)
        try claude("waiting", for: "permission prompt", id, coordinator)
        XCTAssertEqual(state(id, coordinator), .waitingPermission)
        XCTAssertEqual(sink.texts, [])
    }

    /// A Claude that keeps no status file: its hooks are all there is, and a finished tool of the main turn
    /// is the only word that its question was answered.
    func testWithoutAStatusFileTheHooksDecide() throws {
        let (coordinator, id) = try working()
        send(.notificationPermission, to: id, coordinator)
        coordinator.sampleAgentStates()
        XCTAssertEqual(state(id, coordinator), .waitingPermission)
        send(.toolFinished, to: id, coordinator)
        XCTAssertEqual(state(id, coordinator), .working)
    }

    func testASessionThatEndsAtAQuestionIsGone() throws {
        let (coordinator, id) = try working()
        try claude("waiting", for: "permission prompt", id, coordinator)
        send(.sessionEnd, to: id, coordinator)
        XCTAssertNil(coordinator.store.session(id: id))
    }
}
