import os
import XCTest
@testable import LinkCKit

/// A task delegated into a worktree sits in that worktree's inbox. The worktree is a new folder: no session,
/// MCP server or sidebar entry names it yet, so the sweep must find it through the tasks sent to it.
@MainActor
final class SentTaskFoldersTests: XCTestCase {
    nonisolated(unsafe) private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-sent-folders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private final class NoOpNotificationSink: NotificationSink, @unchecked Sendable {
        func deliver(id: String, title: String, body: String) {}
    }

    private func makeCoordinator() -> AppCoordinator {
        let settingsDir = tempDir.appendingPathComponent("settings")
        try? FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        return AppCoordinator(
            terminals: TerminalSessionManager(),
            hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: NoOpNotificationSink(), now: { Date() }),
            claudePath: "/usr/bin/true",
            settingsDir: settingsDir,
            userSettingsURL: tempDir.appendingPathComponent("user-settings.json"),
            manifestDir: tempDir.appendingPathComponent("manifest"),
            modelLists: TestModelLists.none,
            isWatching: { _ in false }
        )
    }

    /// A project with a live session, and a worktree under it that nothing but a sent task names, holding a
    /// task old enough that serving the folder expires it.
    private func projectWithAStaleTaskInANewWorktree(
        _ coordinator: AppCoordinator, agents: (from: AgentKind, to: AgentKind)? = (.claude, .codex), open: Bool? = true
    ) throws -> (task: String, worktree: InboxStore) {
        let project = tempDir.appendingPathComponent("project")
        let worktree = project.appendingPathComponent(".worktrees/feat-x")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        coordinator.store.create(cwd: project.path, title: "delegator", id: "D1", agentKind: .claude)
        coordinator.store.updateState(id: "D1", to: .ready)

        let worktreeInbox = InboxStore(workspaceRoot: worktree.path)
        let created = try worktreeInbox.createTask(from: .claude, to: .codex, prompt: "Implement it", files: [],
                                                   fromProject: ProjectPath.canonical(project.path),
                                                   worktreePath: ProjectPath.canonical(worktree.path))
        var seeded = try worktreeInbox.load()
        seeded.tasks[0] = TaskRecord(
            id: created.id, fromAgent: .claude, toAgent: .codex, prompt: "Implement it", state: .queued,
            createdAt: Date().addingTimeInterval(-61 * 60), fromProject: ProjectPath.canonical(project.path))
        try worktreeInbox.saveRaw(seeded)

        try InboxStore(workspaceRoot: project.path).recordSent(
            SentTask(taskId: created.id, project: ProjectPath.canonical(worktree.path), fromSessionId: "D1",
                     fromAgent: agents?.from, toAgent: agents?.to, open: open))
        return (created.id, worktreeInbox)
    }

    func testTheSweepServesAWorktreeATaskOfAnOpenProjectWasSentTo() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator)

        await coordinator.runSweepTickForTests()

        let task = try XCTUnwrap(worktreeInbox.task(id: taskId))
        XCTAssertEqual(task.state, .expired, "the worktree's queue was not worked: nothing served its folder")
    }

    private var project: URL { tempDir.appendingPathComponent("project") }
    private var worktree: URL { project.appendingPathComponent(".worktrees/feat-x") }

    /// The worktree was removed while its task was open: the sweep does not bring the folder back, marks the
    /// task lost, and tells the delegator once, with the line it types into a delegator for a task that failed.
    func testTheSweepMarksATaskLostWhenItsWorktreeIsRemovedAndTellsItsDelegatorOnce() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, _) = try projectWithAStaleTaskInANewWorktree(coordinator)
        try FileManager.default.removeItem(at: worktree)

        await coordinator.runSweepTickForTests()
        await coordinator.runSweepTickForTests()

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path), "the sweep must not recreate a removed folder")
        let home = InboxStore(workspaceRoot: project.path)
        let record = try XCTUnwrap(home.sentTasks().first)
        XCTAssertEqual(record.taskId, taskId, "the record stays, so get_task can still name the folder")
        XCTAssertNotNil(record.lostAt, "marked lost")
        let notices = try home.load().messages.filter { $0.taskId == taskId }
        XCTAssertEqual(notices.count, 1, "told once, however often it sweeps: \(notices.map(\.prompt))")
        let notice = try XCTUnwrap(notices.first)
        XCTAssertEqual(notice.kind, .completion)
        XCTAssertEqual(notice.toAgent, .claude)
        XCTAssertEqual(notice.fromAgent, .codex)
        XCTAssertTrue(notice.prompt.contains("[linkC task \(taskId.prefix(8))] failed"), notice.prompt)
        XCTAssertTrue(notice.prompt.contains(ProjectPath.canonical(worktree.path)), "names the missing folder: \(notice.prompt)")
        XCTAssertTrue(notice.prompt.contains("no longer exists"), notice.prompt)
    }

    /// A task that ended while its folder was still there, then had the folder removed, lost nothing: its
    /// record was closed by the sweep that saw it end, and a closed record is not alarmed about.
    func testTheSweepDoesNotCallAFinishedTasksRemovedWorktreeLost() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator)
        try worktreeInbox.cancelTask(taskId: taskId, reason: "done with it")
        await coordinator.runSweepTickForTests()
        try FileManager.default.removeItem(at: worktree)

        await coordinator.runSweepTickForTests()

        let home = InboxStore(workspaceRoot: project.path)
        let record = try XCTUnwrap(home.sentTasks().first)
        XCTAssertEqual(record.open, false, "seen to end while the folder was there")
        XCTAssertNil(record.lostAt)
        XCTAssertTrue(try home.load().messages.isEmpty, "nothing to tell")
    }

    /// A record of a task that finished, or one that does not say (written before it was kept), is not
    /// alarmed about when its folder is removed: its report already came, or there is nothing to say it did not.
    func testARecordOfAFinishedTaskIsNeverCalledLostWhenItsFolderIsRemoved() async throws {
        for open in [false, nil] as [Bool?] {
            try? FileManager.default.removeItem(at: tempDir.appendingPathComponent("project"))
            let coordinator = makeCoordinator()
            defer { coordinator.shutdown() }
            _ = try projectWithAStaleTaskInANewWorktree(coordinator, open: open)
            try FileManager.default.removeItem(at: worktree)

            await coordinator.runSweepTickForTests()

            let home = InboxStore(workspaceRoot: project.path)
            XCTAssertNil(try home.sentTasks().first?.lostAt, "\(String(describing: open))")
            XCTAssertTrue(try home.load().messages.isEmpty, "\(String(describing: open)): nothing told")
            XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        }
    }

    /// Finding 6: the folders the sweep watches shrink as tasks finish. A record that is closed, or says
    /// nothing, is not followed, so the folder it names is not served for it.
    func testTheSweepDoesNotServeTheFolderOfATaskThatIsClosed() async throws {
        for open in [false, nil] as [Bool?] {
            try? FileManager.default.removeItem(at: tempDir.appendingPathComponent("project"))
            let coordinator = makeCoordinator()
            defer { coordinator.shutdown() }
            let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator, open: open)

            await coordinator.runSweepTickForTests()

            XCTAssertEqual(try worktreeInbox.task(id: taskId)?.state, .queued,
                           "\(String(describing: open)): no open task was sent there, so nothing served its folder")
        }
    }

    /// A closed record stops the folder being served for the task, not for what is queued in it: a message for a
    /// worker whose session ended is failed by the relay, and only a served folder gets that.
    func testAClosedRecordsFolderIsStillServedWhileAMessageIsQueuedInIt() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (_, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator, open: false)
        let stranded = try worktreeInbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: "W-ended", body: "one more thing")

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try worktreeInbox.message(matching: stranded.id)?.status, .failed,
                       "the relay served the folder and failed a message for a worker that is gone")
    }

    /// A notice queued after its task's record closed (a late one) still goes home.
    func testAClosedRecordsFolderStillSendsAQueuedNoticeHome() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator, open: false)
        try worktreeInbox.cancelTask(taskId: taskId, reason: "done with it")
        _ = try worktreeInbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: taskId, body: "late word")

        await coordinator.runSweepTickForTests()

        let home = InboxStore(workspaceRoot: project.path)
        XCTAssertEqual(try home.load().messages.filter { $0.taskId == taskId }.count, 1, "the notice reached the delegator")
        XCTAssertTrue(try worktreeInbox.fetchPending().isEmpty)
    }

    /// Once what was queued has drained, the folder drops out of the watched set again.
    func testAClosedRecordsFolderIsNotServedOnceNothingIsQueuedInIt() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (_, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator, open: false)
        _ = try worktreeInbox.enqueue(from: .claude, to: .codex, kind: .peerNote, toSessionId: "W-ended", body: "one more thing")
        await coordinator.runSweepTickForTests()
        XCTAssertTrue(try worktreeInbox.fetchPending().isEmpty, "drained")
        var seeded = try worktreeInbox.load()
        let later = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "A later task", state: .queued,
                               createdAt: Date().addingTimeInterval(-61 * 60))
        seeded.tasks.append(later)
        try worktreeInbox.saveRaw(seeded)

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try worktreeInbox.task(id: later.id)?.state, .queued, "no longer served, so its stale task was not expired")
    }

    /// A task that ends in a folder the sweep is watching closes its record in that sweep, so the folder is
    /// dropped from the next.
    func testTheSweepClosesTheRecordOfATaskItSeesEndInItsFolder() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator)
        try worktreeInbox.cancelTask(taskId: taskId, reason: "done with it")

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try InboxStore(workspaceRoot: project.path).sentTasks().first?.open, false)
    }

    /// A completion not yet on its way home keeps the folder served, or it would never get there.
    func testARecordIsClosedOnlyOnceNothingInTheFolderStillNeedsToGoHome() {
        let done = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "x", state: .done)
        let open = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "x", state: .started)
        func message(task: TaskRecord, toSession: String? = nil) -> PendingMessage {
            PendingMessage(fromAgent: .codex, toAgent: .claude, prompt: "[linkC task] done", kind: .completion,
                           taskId: task.id, toSessionId: toSession)
        }

        XCTAssertTrue(AppCoordinator.sentTaskIsFinished(task: done, queued: []))
        XCTAssertTrue(AppCoordinator.sentTaskIsFinished(task: nil, queued: []), "a task the folder no longer holds")
        XCTAssertFalse(AppCoordinator.sentTaskIsFinished(task: done, queued: [message(task: done)]),
                       "its completion has not gone home")
        XCTAssertTrue(AppCoordinator.sentTaskIsFinished(task: done, queued: [message(task: done, toSession: "W1")]),
                      "a message for a worker is not the folder's to forward home")
        XCTAssertFalse(AppCoordinator.sentTaskIsFinished(task: open, queued: []))
    }

    /// A record written before the agents were kept cannot be addressed: it is marked lost and said so in the
    /// log, once, rather than left quiet.
    func testARecordWithNoAgentsIsMarkedLostAndLoggedOnce() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let said = OSAllocatedUnfairLock<[String]>(initialState: [])
        coordinator.logOnce = LogOnce { line in said.withLock { $0.append(line) } }
        let (taskId, _) = try projectWithAStaleTaskInANewWorktree(coordinator, agents: nil)
        try FileManager.default.removeItem(at: worktree)

        await coordinator.runSweepTickForTests()
        await coordinator.runSweepTickForTests()

        let home = InboxStore(workspaceRoot: project.path)
        XCTAssertNotNil(try home.sentTasks().first?.lostAt)
        XCTAssertTrue(try home.load().messages.isEmpty, "no agents to address a notice from")
        let lines = said.withLock { $0 }.filter { $0.contains(ProjectPath.canonical(worktree.path)) }
        XCTAssertEqual(lines.count, 1, "said once, naming the folder: \(said.withLock { $0 })")
        XCTAssertTrue(lines.first?.contains(String(taskId.prefix(8))) == true, lines.first ?? "")
    }

    func testTheSweepDoesNotServeAFolderNoTaskWasSentTo() async throws {
        let coordinator = makeCoordinator()
        defer { coordinator.shutdown() }
        let (taskId, worktreeInbox) = try projectWithAStaleTaskInANewWorktree(coordinator)
        let project = tempDir.appendingPathComponent("project")
        var inbox = try InboxStore(workspaceRoot: project.path).load()
        inbox.sentTasks = []
        try InboxStore(workspaceRoot: project.path).saveRaw(inbox)

        await coordinator.runSweepTickForTests()

        XCTAssertEqual(try worktreeInbox.task(id: taskId)?.state, .queued)
    }
}
