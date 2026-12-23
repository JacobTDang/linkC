import XCTest
@testable import LinkCKit

/// `linkc_delegate_task` with `role: "manager"`: a sub-orchestrator, which starts workers of its own.
final class DelegateManagerTests: XCTestCase {
    private var root: URL!
    private var inbox: InboxStore!
    private var projects: KnownProjectsFile!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-delegate-mgr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectPath.canonical(root.path), isDirectory: true)
        inbox = InboxStore(workspaceRoot: root.path)
        projects = KnownProjectsFile(url: root.appendingPathComponent("projects.json"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private struct OneWorktree: WorktreeProvisioning {
        let path: String
        func provide(branch: String, base: String?, in projectRoot: String) throws -> ProvidedWorktree {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return ProvidedWorktree(path: path, created: true)
        }
    }

    private func server(as session: String? = "orch", models: AgentModelSettings = .seeded) -> MCPServer {
        MCPServer(workspaceRoot: root.path, inboxStore: inbox,
                  environment: ["LINKC_AGENT": "claude"].merging(session.map { ["LINKC_SESSION": $0] } ?? [:]) { $1 },
                  ancestorResolver: { _ in nil }, modelSettings: { models }, sessionResolver: { nil }, usageReaders: [:],
                  kiloModels: { _ in [] }, modelLists: TestModelLists.none, knownProjects: projects,
                  worktrees: OneWorktree(path: root.appendingPathComponent(".worktrees/feat-x").path))
    }

    private func delegate(_ server: MCPServer, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        try call(server, "linkc_delegate_task", arguments)
    }

    private func call(_ server: MCPServer, _ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        if let failure = json["error"] as? [String: Any] { return (failure["message"] as? String ?? "", true) }
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        return (((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result["isError"] as? Bool ?? false)
    }

    private func publish(_ id: String, role: String) throws {
        try projects.write([KnownProject(path: root.path, sessions: [
            .init(id: id, agent: "claude", activity: .busy, title: "Fix the form", role: role, parent: role == "orchestrator" ? nil : "orch"),
        ])])
    }

    func testAManagerIsClaudeCodeOnItsDeepTierUnlessNamed() throws {
        let result = try delegate(server(), ["prompt": "Lead the rewrite", "role": "manager"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("manager"), result.text)
        let task = try XCTUnwrap(inbox.openTasks().first)
        XCTAssertEqual(task.role, .manager)
        XCTAssertEqual(task.toAgent, .claude)
        XCTAssertEqual(task.tier, .deep)
        XCTAssertEqual(task.fromSessionId, "orch")
    }

    func testANamedAgentTierAndModelAreKept() throws {
        XCTAssertFalse(try delegate(server(), ["to": "codex", "prompt": "a", "role": "manager"]).isError)
        XCTAssertFalse(try delegate(server(), ["to": "codex", "prompt": "b", "role": "manager", "tier": "standard"]).isError)
        XCTAssertEqual(try inbox.openTasks().map(\.toAgent), [.codex, .codex])
        XCTAssertEqual(try inbox.openTasks().map(\.tier), [.deep, .standard])
    }

    func testAWorkerIsTheDefaultAndKeepsItsTier() throws {
        XCTAssertFalse(try delegate(server(), ["to": "claude", "prompt": "a"]).isError)
        XCTAssertFalse(try delegate(server(), ["to": "claude", "prompt": "b", "role": "worker"]).isError)
        XCTAssertEqual(try inbox.openTasks().map(\.isForManager), [false, false])
        XCTAssertEqual(try inbox.openTasks().map(\.tier), [.standard, .standard])
    }

    func testARoleThatCannotBeStartedIsRefused() throws {
        for role in ["orchestrator", "boss", 3] as [Any] {
            let result = try delegate(server(), ["prompt": "a", "role": role])
            XCTAssertTrue(result.isError, "\(role)")
            XCTAssertTrue(result.text.contains("role must be worker or manager"), result.text)
        }
        XCTAssertTrue(try inbox.openTasks().isEmpty)
    }

    /// Two levels: a session that carries a task starts workers, never managers.
    func testASessionCarryingATaskCannotStartAManagerButCanStartAWorker() throws {
        let held = try inbox.createTask(from: .claude, to: .claude, fromSessionId: "orch", prompt: "Lead it", files: [], role: .manager)
        try inbox.markTaskDelivered(taskId: held.id, sessionId: "m")
        let refused = try delegate(server(as: "m"), ["prompt": "Lead a part", "role": "manager"])
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("only an orchestrator can start a manager"), refused.text)
        XCTAssertFalse(try delegate(server(as: "m"), ["to": "codex", "prompt": "Do a part"]).isError)
    }

    func testAManagerWithNoTaskLeftCannotStartOneEither() throws {
        for role in ["manager", "worker"] {
            try publish("m", role: role)
            let refused = try delegate(server(as: "m"), ["prompt": "Lead a part", "role": "manager"])
            XCTAssertTrue(refused.isError)
            XCTAssertTrue(refused.text.contains("this session is a \(role)"), refused.text)
        }
        try publish("orch", role: "orchestrator")
        XCTAssertFalse(try delegate(server(), ["prompt": "Lead it", "role": "manager"]).isError)
    }

    /// A manager's worktree keeps the project it was made from, which is how that project's mods find it.
    func testAWorktreesTaskSaysWhichProjectItWasMadeFrom() throws {
        let result = try delegate(server(), ["prompt": "Lead it", "role": "manager", "worktree": "feat/x"])
        XCTAssertFalse(result.isError, result.text)
        let placed = InboxStore(workspaceRoot: root.appendingPathComponent(".worktrees/feat-x").path)
        XCTAssertEqual(try placed.openTasks().first?.worktreeOf, root.path)
    }

    func testTheTaskAndTheProjectListSayWhatASessionIs() throws {
        _ = try delegate(server(), ["prompt": "Lead it", "role": "manager"])
        let task = try XCTUnwrap(inbox.openTasks().first)
        XCTAssertTrue(try call(server(), "linkc_get_task", ["task_id": task.id]).text.contains("- **Role:** manager"))
        XCTAssertTrue(try call(server(), "linkc_my_tasks", [:]).text.contains("(manager)"))
        try publish("m", role: "manager")
        let listed = try call(server(), "linkc_list_projects", [:]).text
        XCTAssertTrue(listed.contains("session m, claude, busy, \"Fix the form\", manager started by session orch"), listed)
    }
}
