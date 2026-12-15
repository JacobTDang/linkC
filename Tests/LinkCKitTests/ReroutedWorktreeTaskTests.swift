import XCTest
@testable import LinkCKit

/// A task sent to another folder (a worktree) that was rerouted: the delegator's record follows the copy, but the
/// id the delegator was given for the original still names something, and says where its work went.
final class ReroutedWorktreeTaskTests: XCTestCase {
    private var root: URL!
    private var inbox: InboxStore!
    private var worktree: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-rerouted-wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectPath.canonical(root.path), isDirectory: true)
        inbox = InboxStore(workspaceRoot: root.path)
        let folder = root.appendingPathComponent(".worktrees/feat-x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        worktree = InboxStore(workspaceRoot: ProjectPath.canonical(folder.path))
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

    /// A codex task in the worktree that hit its limit and was rerouted to cursor, the way the relay does it: the
    /// original cancelled and pointing at its copy, and the delegator's record following the copy.
    private func aReroutedTask() throws -> (original: TaskRecord, copy: TaskRecord) {
        let path = worktree.workspaceRoot
        let original = try worktree.createTask(
            from: .claude, to: .codex, prompt: "Implement it", files: [], fromProject: root.path, worktreePath: path)
        try inbox.recordSent(SentTask(taskId: original.id, project: path, fromSessionId: "D1",
                                      fromAgent: .claude, toAgent: .codex, open: true))
        try worktree.markTaskDelivered(taskId: original.id, sessionId: "W1")
        try worktree.cancelTask(taskId: original.id, reason: "rerouted to Cursor after limit")
        let copy = try worktree.createTask(
            from: .claude, to: .cursor, prompt: "Implement it", files: [], hop: 1, force: true,
            fromProject: root.path, worktreePath: path)
        try worktree.markRerouted(taskId: original.id, to: copy.id)
        XCTAssertTrue(try inbox.replaceSent(taskId: original.id, with: copy.id, toAgent: .cursor))
        return (original, copy)
    }

    func testAMessageForTheOriginalOfAReroutedWorktreeTaskNamesItsCopy() throws {
        let (original, copy) = try aReroutedTask()

        let result = try call("linkc_send_message", ["message": "one more thing", "task_id": original.id])

        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("rerouted"), result.text)
        XCTAssertTrue(result.text.contains(copy.id), "names the copy: \(result.text)")
        XCTAssertFalse(result.text.lowercased().contains("not found"), result.text)
        XCTAssertTrue(try worktree.fetchPending().isEmpty, "nothing queued for a worker that is no longer on the task")
    }

    func testTheOriginalCanBeFoundByItsShortIdToo() throws {
        let (original, copy) = try aReroutedTask()

        let result = try call("linkc_send_message", ["message": "one more thing", "task_id": original.shortId])

        XCTAssertTrue(result.isError && result.text.contains(copy.id), result.text)
    }

    func testGetTaskForTheOriginalShowsItCancelledNotMissing() throws {
        let (original, _) = try aReroutedTask()

        let shown = try call("linkc_get_task", ["task_id": original.id])

        XCTAssertFalse(shown.isError, shown.text)
        XCTAssertTrue(shown.text.contains(original.shortId), shown.text)
        XCTAssertTrue(shown.text.lowercased().contains("cancelled"), shown.text)
    }

    func testTheCopyIsStillAddressedByItsOwnId() throws {
        let (_, copy) = try aReroutedTask()
        try worktree.markTaskDelivered(taskId: copy.id, sessionId: "W2")

        let result = try call("linkc_send_message", ["message": "carry on", "task_id": copy.id])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try worktree.fetchPending().first?.toSessionId, "W2")
    }

    func testAnIdThatNeverNamedAnythingIsStillNotFound() throws {
        _ = try aReroutedTask()

        let result = try call("linkc_send_message", ["message": "hi", "task_id": "deadbeef-0000"])

        XCTAssertTrue(result.isError)
        XCTAssertFalse(result.text.contains("rerouted"), result.text)
    }

    func testARecordRemembersEveryIdItStoodForAcrossTwoReroutes() throws {
        let first = UUID().uuidString, second = UUID().uuidString, third = UUID().uuidString
        try inbox.recordSent(SentTask(taskId: first, project: "/p/wt", open: true))

        _ = try inbox.replaceSent(taskId: first, with: second)
        _ = try inbox.replaceSent(taskId: second, with: third)

        let record = try XCTUnwrap(inbox.sentTasks().first)
        XCTAssertEqual(record.taskId, third)
        XCTAssertEqual(record.replaced, [first, second])
        XCTAssertEqual(try inbox.sentTaskReplaced(matching: first)?.pointer.taskId, third)
        XCTAssertEqual(try inbox.sentTaskReplaced(matching: second)?.originalId, second)
        XCTAssertEqual(try inbox.sentTaskReplaced(matching: String(first.prefix(8)))?.originalId, first)
        XCTAssertNil(try inbox.sentTaskReplaced(matching: third), "the current id is the record's own, not a replaced one")
        XCTAssertNil(try inbox.sentTaskReplaced(matching: "short"))
    }
}
