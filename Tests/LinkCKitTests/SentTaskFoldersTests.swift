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
        _ coordinator: AppCoordinator, agents: (from: AgentKind, to: AgentKind)? = (.claude, .codex)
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
                     fromAgent: agents?.from, toAgent: agents?.to))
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

    /// A task that ended while its folder was still there, then had the folder removed, lost nothing.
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
        XCTAssertEqual(record.ended, true, "seen to end while the folder was there")
        XCTAssertNil(record.lostAt)
        XCTAssertTrue(try home.load().messages.isEmpty, "nothing to tell")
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
