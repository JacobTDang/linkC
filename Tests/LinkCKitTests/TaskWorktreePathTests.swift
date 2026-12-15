import XCTest
@testable import LinkCKit

/// The worktree a task runs in: kept on the task, shown by `linkc_get_task`, and optional on disk so an
/// inbox written before it existed still reads.
final class TaskWorktreePathTests: XCTestCase {
    private var tempDir: URL!
    private var store: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-task-worktree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = InboxStore(workspaceRoot: tempDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func rewriteTasks(_ change: (inout [String: Any]) -> Void) throws {
        let path = tempDir.appendingPathComponent(".linkc/inbox.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var tasks = try XCTUnwrap(json["tasks"] as? [[String: Any]])
        for i in tasks.indices { change(&tasks[i]) }
        json["tasks"] = tasks
        try JSONSerialization.data(withJSONObject: json).write(to: path)
    }

    func testATaskKeepsTheWorktreeItWasCreatedFor() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [], worktreePath: "/p/.worktrees/feat-x")

        XCTAssertEqual(task.worktreePath, "/p/.worktrees/feat-x")
        XCTAssertEqual(try store.task(id: task.id)?.worktreePath, "/p/.worktrees/feat-x")
    }

    func testATaskWithoutAWorktreeHasNone() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])

        XCTAssertNil(try XCTUnwrap(store.task(id: task.id)).worktreePath)
    }

    /// A decode failure takes the whole inbox down, so a row from before the field must still read.
    func testARowWrittenBeforeWorktreePathsStillDecodes() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [], worktreePath: "/p/.worktrees/feat-x")
        try rewriteTasks { $0.removeValue(forKey: "worktreePath") }

        let reloaded = try XCTUnwrap(InboxStore(workspaceRoot: tempDir.path).task(id: task.id))

        XCTAssertNil(reloaded.worktreePath)
        XCTAssertEqual(reloaded.prompt, "Do it")
    }

    /// A task with no worktree writes exactly the fields an older build reads.
    func testATaskWithoutAWorktreeWritesNoWorktreeKey() throws {
        _ = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])

        let raw = try String(contentsOf: tempDir.appendingPathComponent(".linkc/inbox.json"), encoding: .utf8)

        XCTAssertFalse(raw.contains("worktreePath"))
    }

    func testGetTaskShowsTheWorktree() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [], worktreePath: "/p/.worktrees/feat-x")
        let server = MCPServer(workspaceRoot: tempDir.path, inboxStore: store, environment: ["LINKC_AGENT": "claude"],
                               ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                               usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none)
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": "linkc_get_task", "arguments": ["task_id": task.id]]]

        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: response) as? [String: Any])?["result"] as? [String: Any])
        let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first?["text"]) as? String)

        XCTAssertTrue(text.contains("- **Worktree:** /p/.worktrees/feat-x"), text)
    }
}
