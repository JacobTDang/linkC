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
    private func projectWithAStaleTaskInANewWorktree(_ coordinator: AppCoordinator) throws -> (task: String, worktree: InboxStore) {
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
            SentTask(taskId: created.id, project: ProjectPath.canonical(worktree.path), fromSessionId: "D1"))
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
