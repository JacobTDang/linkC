import XCTest
@testable import LinkCKit

/// A task delegated into a worktree is followed through the delegator's sent-task record. When that folder is
/// removed (`git worktree remove`, a deleted checkout) the inbox the task lived in goes with it, and the record
/// points at nothing: the delegator is told the task is gone and where it was, not that it never existed.
final class RemovedWorktreeTests: XCTestCase {
    private var root: URL!
    private var inbox: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-removed-wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectPath.canonical(root.path), isDirectory: true)
        inbox = InboxStore(workspaceRoot: root.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func server() -> MCPServer {
        MCPServer(workspaceRoot: root.path, inboxStore: inbox, environment: ["LINKC_AGENT": "claude"],
                  ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                  usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none,
                  knownProjects: KnownProjectsFile(url: root.appendingPathComponent("projects.json")))
    }

    private func call(_ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server().handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    /// A task in a worktree folder, recorded as sent from the project (`open`: as still open, or as finished);
    /// then the worktree is removed.
    private func aTaskWhoseWorktreeWasRemoved(open: Bool? = true) throws -> (task: TaskRecord, worktree: String) {
        let worktree = root.appendingPathComponent(".worktrees/feat-x")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let path = ProjectPath.canonical(worktree.path)
        let task = try InboxStore(workspaceRoot: path).createTask(
            from: .claude, to: .codex, prompt: "Implement it", files: [],
            fromProject: root.path, worktreePath: path)
        try inbox.recordSent(SentTask(taskId: task.id, project: path, open: open))
        try FileManager.default.removeItem(at: worktree)
        return (task, path)
    }

    func testGetTaskSaysTheTaskIsGoneAndNamesTheRemovedFolder() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved()

        let shown = try call("linkc_get_task", ["task_id": task.id])

        XCTAssertTrue(shown.isError, shown.text)
        XCTAssertTrue(shown.text.contains(worktree), "names the missing folder: \(shown.text)")
        XCTAssertTrue(shown.text.contains("no longer exists"), shown.text)
        XCTAssertTrue(shown.text.contains(task.shortId), shown.text)
        XCTAssertFalse(shown.text.lowercased().contains("not found"), "not the answer for a task that never existed: \(shown.text)")
    }

    func testAskingAboutARemovedWorktreeDoesNotRecreateItOrForgetTheTask() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved()

        _ = try call("linkc_get_task", ["task_id": task.id])
        let again = try call("linkc_get_task", ["task_id": task.id])

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree), "a read must not bring the folder back")
        XCTAssertTrue(again.text.contains(worktree), "still told where it was: \(again.text)")
        XCTAssertEqual(try inbox.sentTasks().map(\.taskId), [task.id], "get_task is a read: the record stays")
    }

    func testAMessageToATaskInARemovedWorktreeIsRefusedNamingTheFolder() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved()

        let sent = try call("linkc_send_message", ["task_id": task.id, "message": "Carry on."])

        XCTAssertTrue(sent.isError, sent.text)
        XCTAssertTrue(sent.text.contains(worktree) && sent.text.contains("no longer exists"), sent.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
    }

    func testMyTasksListsTheGoneTaskOnceNamingTheFolder() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved()

        let first = try call("linkc_my_tasks", [:])
        let second = try call("linkc_my_tasks", [:])

        XCTAssertFalse(first.isError, first.text)
        XCTAssertTrue(first.text.contains(worktree) && first.text.contains("no longer exists"), first.text)
        XCTAssertTrue(first.text.contains(task.shortId), first.text)
        XCTAssertFalse(second.text.contains(worktree), "told once, then the record is dropped: \(second.text)")
        XCTAssertTrue(try inbox.sentTasks().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
    }

    // MARK: - A task that finished before its worktree was removed

    func testGetTaskSaysTheFolderWasRemovedAfterTheTaskFinished() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved(open: false)

        let shown = try call("linkc_get_task", ["task_id": task.id])

        XCTAssertTrue(shown.text.contains(worktree), "names the missing folder: \(shown.text)")
        XCTAssertTrue(shown.text.contains("removed after the task finished"), shown.text)
        XCTAssertFalse(shown.text.contains("no report will come"), shown.text)
        XCTAssertFalse(shown.text.contains("is gone"), shown.text)
    }

    func testARecordThatDoesNotSayIsTreatedAsFinished() throws {
        let (task, _) = try aTaskWhoseWorktreeWasRemoved(open: nil)

        let shown = try call("linkc_get_task", ["task_id": task.id])

        XCTAssertTrue(shown.text.contains("removed after the task finished"), shown.text)
        XCTAssertFalse(shown.text.contains("no report will come"), shown.text)
    }

    func testAMessageToAFinishedTaskInARemovedWorktreeSaysSo() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved(open: false)

        let sent = try call("linkc_send_message", ["task_id": task.id, "message": "Carry on."])

        XCTAssertTrue(sent.isError, sent.text)
        XCTAssertTrue(sent.text.contains(worktree) && sent.text.contains("removed after the task finished"), sent.text)
        XCTAssertFalse(sent.text.contains("no report will come"), sent.text)
    }

    func testMyTasksListsTheFinishedTaskOnceWithoutCallingItLost() throws {
        let (task, worktree) = try aTaskWhoseWorktreeWasRemoved(open: false)

        let first = try call("linkc_my_tasks", [:])
        let second = try call("linkc_my_tasks", [:])

        XCTAssertTrue(first.text.contains(worktree) && first.text.contains("removed after the task finished"), first.text)
        XCTAssertTrue(first.text.contains(task.shortId), first.text)
        XCTAssertFalse(first.text.contains("no report will come"), first.text)
        XCTAssertFalse(second.text.contains(worktree), second.text)
    }

    /// The folder is there but the task is not (a closed task pruned from its inbox): that is not a removed
    /// folder, and keeps its plain answer.
    func testATaskPrunedFromAFolderThatStillExistsIsNotCalledGone() throws {
        let folder = root.appendingPathComponent(".worktrees/feat-y")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try inbox.recordSent(SentTask(taskId: "11111111-2222-3333-4444-555555555555", project: ProjectPath.canonical(folder.path)))

        let shown = try call("linkc_get_task", ["task_id": "11111111-2222-3333-4444-555555555555"])

        XCTAssertTrue(shown.isError, shown.text)
        XCTAssertFalse(shown.text.contains("no longer exists"), shown.text)
        XCTAssertTrue(try inbox.sentTasks().isEmpty, "its record has nothing left to point at")
    }
}
