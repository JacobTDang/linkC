import XCTest
@testable import LinkCKit

/// What a session is for (`SessionRole`): the user's label, or what linkC started it as, and what follows from it.
final class SessionRoleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-role-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectPath.canonical(root.path), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func session(
        _ id: String, _ state: SessionState = .ready, started role: SessionRole? = nil, for task: String = "T", by parent: String? = nil,
        home: String? = nil, worker: Bool? = nil, idleFor seconds: TimeInterval = 0, cwd: String = "/p"
    ) -> Session {
        Session(id: id, cwd: cwd, title: id, state: state, stateChangedAt: now.addingTimeInterval(-seconds), agentKind: .claude,
                modelTier: .deep, isWorker: worker ?? (role != nil),
                origin: role.map { SessionOrigin(role: $0, taskId: task, parentSessionId: parent, homeProject: home) })
    }

    private func task(
        _ id: String, role: SessionRole? = nil, state: TaskState = .queued, from: String? = nil, to assignee: String? = nil,
        endedAgo: TimeInterval = 0
    ) -> TaskRecord {
        TaskRecord(id: id, fromAgent: .claude, fromSessionId: from, tier: .deep, toAgent: .claude, assigneeSessionId: assignee,
                   prompt: id, state: state, createdAt: now.addingTimeInterval(-7200),
                   finishedAt: state.isOpen ? nil : now.addingTimeInterval(-endedAgo), role: role)
    }

    // MARK: - What a session is

    func testASessionIsWhatTheUserLabelledItElseWhatLinkCStartedItAs() {
        XCTAssertNil(SessionRole.of(session("mine"), label: nil), "a session the user opened has no role")
        XCTAssertEqual(SessionRole.of(session("mine"), label: .orchestrator), .orchestrator)
        XCTAssertEqual(SessionRole.of(session("m", started: .manager), label: nil), .manager)
        XCTAssertEqual(SessionRole.of(session("w", started: .worker), label: nil), .worker)
        XCTAssertEqual(SessionRole.of(session("w", worker: true), label: nil), .worker, "a worker an older linkC started")
        XCTAssertEqual(SessionRole.of(session("w", started: .worker), label: .manager), .manager, "the user's label wins")
    }

    /// Typing into a worker makes it the user's. A manager the user talks to is still the manager.
    func testAManagerTheUserTypedIntoStaysAManagerAndAWorkerIsTheirs() {
        XCTAssertEqual(SessionRole.of(session("m", started: .manager, worker: false), label: nil), .manager)
        XCTAssertNil(SessionRole.of(session("w", started: .worker, worker: false), label: nil))
    }

    // MARK: - Which session takes a task

    private func plan(_ tasks: [TaskRecord], _ sessions: [Session]) -> [String: WorkerClaim] {
        WorkerClaims.plan(queued: tasks, sessions: sessions, holdingUnreported: [], ready: Set(sessions.map(\.id)), now: now)
    }

    /// A manager starts with an empty context: neither an idle worker, nor another task's manager, nor the
    /// user's own session is given its task.
    func testAManagersTaskGoesOnlyToTheSessionStartedForIt() {
        let others = [session("mine"), session("w", started: .worker), session("m1", started: .manager, for: "other")]
        XCTAssertEqual(plan([task("T", role: .manager)], others)["T"], .spawn)
        XCTAssertEqual(plan([task("T", role: .manager)], others + [session("m2", started: .manager, for: "T")])["T"], .deliver(to: "m2"))
    }

    func testAnIdleManagerIsNeverGivenAWorkersTask() {
        XCTAssertEqual(plan([task("T")], [session("m", started: .manager, for: "done")])["T"], .spawn)
    }

    /// An agent whose linkc-mcp is older than roles rewrites the inbox without them. The session started for the
    /// task still leads it, ahead of any idle worker.
    func testAManagerKeepsItsTaskWhenAnOlderLinkCDropsTheRole() {
        let sessions = [session("w", started: .worker), session("m", started: .manager, for: "T")]
        XCTAssertEqual(plan([task("T")], sessions)["T"], .deliver(to: "m"))
        XCTAssertEqual(plan([task("U")], sessions)["U"], .deliver(to: "w"))
    }

    // MARK: - How long a manager stays

    private func closable(_ sessions: [Session], _ tasks: [TaskRecord], sent: [SentTask] = [], limited: Set<String> = []) -> [String] {
        WorkerReaper.closable(sessions: sessions, tasks: tasks, sent: sent, lastTypedAt: [:], subagents: { _ in 0 }, subagentsEndedAt: [:],
                              limited: limited, now: now)
    }

    func testAManagerStaysForFollowUpsForAnHourAfterItGoesIdle() {
        let reported = task("T", role: .manager, state: .done, to: "m", endedAgo: 3590)
        XCTAssertEqual(closable([session("m", .finished, started: .manager, idleFor: 3590)], [reported]), [])
        XCTAssertEqual(closable([session("m", .finished, started: .manager, idleFor: 3600)], [reported]), ["m"])
        XCTAssertEqual(closable([session("w", .finished, started: .worker, idleFor: 61)], [task("T", state: .done, to: "w", endedAgo: 61)]), ["w"],
                       "a worker still closes a minute after its task")
    }

    /// A follow-up after its report: it holds no task itself, and a worker is out for it, here or in a worktree.
    func testAManagerWaitingOnAWorkerIsNeverClosed() {
        let manager = session("m", .finished, started: .manager, idleFor: 90_000)
        let reported = task("T", role: .manager, state: .done, to: "m", endedAgo: 90_000)
        XCTAssertEqual(closable([manager], [reported]), ["m"])
        XCTAssertEqual(closable([manager], [reported, task("U", state: .started, from: "m", to: "w")]), [])
        let away = SentTask(taskId: "V", project: "/p/.worktrees/x", fromSessionId: "m", open: true)
        XCTAssertEqual(closable([manager], [reported], sent: [away]), [])
        XCTAssertTrue(CloseRequest.refusal(for: reported, among: [reported], sent: [away])?.contains("waiting on task V") == true)
        let lost = SentTask(taskId: "V", project: "/p/.worktrees/x", fromSessionId: "m", open: true, lostAt: now)
        XCTAssertEqual(closable([manager], [reported], sent: [lost]), ["m"], "nothing comes back from a folder that is gone")
        XCTAssertNil(CloseRequest.refusal(for: reported, among: [reported], sent: [lost]))
    }

    /// The orchestrator may close a manager once it has answered a follow-up, not while it may still be reading it.
    func testAManagerThatAnsweredAFollowUpCanBeClosedOnRequest() {
        let reported = task("T", role: .manager, state: .done, to: "m", endedAgo: 600)
        func decide(idleFor seconds: TimeInterval, typedAgo: TimeInterval) -> CloseDecision {
            WorkerReaper.decision(for: CloseRequest(by: .delegator), task: reported, among: [reported],
                                  session: session("m", .finished, started: .manager, idleFor: seconds), onScreen: false,
                                  lastTypedAt: now.addingTimeInterval(-typedAgo), subagents: 0)
        }
        XCTAssertEqual(decide(idleFor: 100, typedAgo: 300), .close(sessionId: "m"))
        guard case .refuse = decide(idleFor: 400, typedAgo: 300) else { return XCTFail("it has not answered yet") }
    }

    /// Its task moved to another agent at a usage limit: nothing is left for it to follow up on.
    func testAManagerStoppedAtALimitClosesLikeAWorker() {
        XCTAssertEqual(closable([session("m", .error, started: .manager, idleFor: 61)],
                                [task("T", role: .manager, state: .cancelled, to: "m", endedAgo: 61)], limited: ["m"]), ["m"])
    }

    // MARK: - Kept across a relaunch

    func testWhatASessionWasStartedAsSurvivesTheManifest() throws {
        let origin = SessionOrigin(role: .manager, taskId: "T", parentSessionId: "lead", homeProject: "/p")
        let entry = RestorableSession(linkcId: "m", cwd: "/p", title: "m", isWorker: true, origin: origin)
        XCTAssertEqual(try JSONDecoder().decode(RestorableSession.self, from: JSONEncoder().encode(entry)).origin, origin)
        let older = #"{"linkcId":"w","cwd":"/p","title":"w","isWorker":true}"#
        XCTAssertNil(try JSONDecoder().decode(RestorableSession.self, from: Data(older.utf8)).origin)
    }

    // MARK: - The task

    func testATaskWrittenBeforeRolesStillDecodes() throws {
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(task("T", role: .manager))) as? [String: Any])
        XCTAssertEqual(row["role"] as? String, "manager")
        row["role"] = nil
        let older = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: row))
        XCTAssertNil(older.role)
        XCTAssertFalse(older.isForManager)
    }

    /// A manager waits on the work of others, so its task has a day to report where a worker's has four hours.
    func testAManagersTaskHasADayToReport() throws {
        let inbox = InboxStore(workspaceRoot: root.path)
        let made = try inbox.createTask(from: .claude, to: .claude, prompt: "Lead it", files: [], role: .manager)
        try inbox.markTaskDelivered(taskId: made.id, sessionId: "m")
        try inbox.markTaskStarted(taskId: made.id)
        let started = try XCTUnwrap(inbox.task(id: made.id))
        XCTAssertEqual(started.role, .manager)
        XCTAssertGreaterThan(started.leaseExpiresAt.timeIntervalSinceNow, 23 * 3600)
        try inbox.reportTask(taskId: made.id, report: TaskReport(status: "done", summary: "ok", sha: nil))
        XCTAssertGreaterThan(try XCTUnwrap(inbox.task(id: made.id)).leaseExpiresAt.timeIntervalSinceNow, 23 * 3600)
        let worker = try inbox.createTask(from: .claude, to: .claude, prompt: "Do it", files: [])
        XCTAssertLessThan(worker.leaseExpiresAt.timeIntervalSinceNow, 5 * 3600)
    }

    func testTheSameWorkForAManagerAndForAWorkerAreTwoTasks() throws {
        let inbox = InboxStore(workspaceRoot: root.path)
        let worker = try inbox.createTask(from: .claude, to: .claude, prompt: "Fix it", files: [])
        let manager = try inbox.createTask(from: .claude, to: .claude, prompt: "Fix it", files: [], role: .manager)
        XCTAssertNotEqual(worker.id, manager.id)
        XCTAssertEqual(try inbox.createTask(from: .claude, to: .claude, prompt: "Fix it", files: [], role: .manager).id, manager.id)
    }

    /// Two managers may send the same words. Each waits for its own report.
    func testTheSameWorkFromTwoSessionsAreTwoTasks() throws {
        let inbox = InboxStore(workspaceRoot: root.path)
        func send(from session: String) throws -> String {
            try inbox.createTask(from: .claude, to: .codex, fromSessionId: session, prompt: "Run the tests", files: []).id
        }
        let first = try send(from: "m1")
        XCTAssertNotEqual(first, try send(from: "m2"))
        XCTAssertEqual(first, try send(from: "m1"), "sent again by the same session, it is the same task")
    }

    /// A manager hands out parts of the files it was given, so its own claim on them does not stand in the way,
    /// and neither does its worker's when that worker passes some on. Anyone else's claim still does.
    func testAManagersOwnClaimDoesNotKeepItsWorkersFromTheFiles() throws {
        let inbox = InboxStore(workspaceRoot: root.path)
        let lead = try inbox.createTask(from: .claude, to: .claude, fromSessionId: "orch", prompt: "Lead it", files: ["a.swift", "b.swift"], role: .manager)
        try inbox.markTaskDelivered(taskId: lead.id, sessionId: "m")
        let part = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "m", prompt: "Part a", files: ["a.swift"], hop: 1)
        try inbox.markTaskDelivered(taskId: part.id, sessionId: "w")
        XCTAssertNoThrow(try inbox.createTask(from: .codex, to: .agy, fromSessionId: "w", prompt: "Look a up", files: ["a.swift"], hop: 2))
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .agy, fromSessionId: "someone else", prompt: "Take b", files: ["b.swift"])) {
            guard case InboxError.leaseConflict = $0 else { return XCTFail("\($0)") }
        }
    }

    // MARK: - The brief

    @MainActor
    func testAManagersBriefTellsItToLeadAndToKeepTheDetailsToItself() {
        let brief = AppCoordinator.deliveryFrame(for: task("T-1", role: .manager, from: "orch-1"))
        XCTAssertTrue(brief.hasPrefix("[linkC task T-1 from Claude Code]"), brief)
        for part in ["You are the manager of this work", "linkc_delegate_task", "subagents", "end your turn",
                     #"linkc_send_message(session: "orch-1")"#, #"linkc_complete_task("T-1""#, "Do not send progress notes"] {
            XCTAssertTrue(brief.contains(part), "missing: \(part)\n\(brief)")
        }
        XCTAssertFalse(AppCoordinator.deliveryFrame(for: task("T-1", from: "orch-1")).contains("You are the manager"))
        XCTAssertEqual(AppCoordinator.deliveryFrame(for: task("T-1", from: "orch-1"), toManager: true), brief,
                       "the session is a manager, whatever an older linkC left of the task's role")
    }

    // MARK: - What agents and mods see

    func testThePublishedSessionSaysWhatItIsAndWhoStartedIt() throws {
        let sessions = [session("lead"), session("m", started: .manager, by: "lead"), session("w", started: .worker, by: "m"), session("plain")]
        let labels: [String: SessionRole] = ["lead": .orchestrator]
        let published = try XCTUnwrap(KnownProjectsPublisher.projects(
            sidebar: ["/p"], mcpFolders: [], sessions: sessions, role: { SessionRole.of($0, label: labels[$0.id]) }).first).sessions
        XCTAssertEqual(published.map(\.id), ["lead", "m", "plain", "w"])
        XCTAssertEqual(published.map(\.role), ["orchestrator", "manager", nil, "worker"])
        XCTAssertEqual(published.map(\.parent), [nil, "lead", nil, "m"])
    }

    func testAModSeesTheRoleAndTheSessionThatStartedIt() {
        let labels: [String: SessionRole] = ["lead": .orchestrator]
        let seen = ModSessionSnapshot.list(
            [session("lead"), session("m", started: .manager, by: "lead"), session("plain")], tasks: { _ in [] }, subagents: { _ in nil },
            role: { SessionRole.of($0, label: labels[$0.id]) })
        func value(_ index: Int, _ key: String) -> JSONValue? {
            guard case .object(let json) = seen[index].json else { return nil }
            return json[key]
        }
        XCTAssertEqual((0..<3).map { value($0, "role") }, [.string("orchestrator"), .string("manager"), .null])
        XCTAssertEqual((0..<3).map { value($0, "parent") }, [.null, .string("lead"), .null])
        XCTAssertEqual(value(1, "worker"), .bool(true), "linkC started it for a task, as before")
    }

    func testASessionStartedInAWorktreeIsAlsoNewsToItsHomeProject() throws {
        let event = try XCTUnwrap(ModEvents.session(session("m", started: .manager, home: "/p", cwd: "/p/.worktrees/x"), change: .created))
        XCTAssertEqual(event.project, "/p/.worktrees/x")
        XCTAssertEqual(event.home, "/p")
    }
}
