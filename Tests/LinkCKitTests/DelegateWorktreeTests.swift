import XCTest
@testable import LinkCKit

/// `linkc_delegate_task` with `worktree` and `base`: the worker works in that branch's git worktree. The
/// task is created in the worktree's own inbox, which is where a worker started in that folder looks for it,
/// and the delegator follows it through its sent-task record.
final class DelegateWorktreeTests: XCTestCase {
    private var root: URL!
    private var inbox: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-delegate-wt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectPath.canonical(root.path), isDirectory: true)
        inbox = InboxStore(workspaceRoot: root.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    /// Answers every request with one worktree, made as a folder here, and notes what was asked.
    private final class FakeWorktrees: WorktreeProvisioning, @unchecked Sendable {
        struct Request: Equatable { let branch: String; let base: String?; let root: String }
        private let lock = NSLock()
        private var asked: [Request] = []
        let outcome: Result<ProvidedWorktree, Error>

        init(_ outcome: Result<ProvidedWorktree, Error>) { self.outcome = outcome }

        var requests: [Request] { lock.withLock { asked } }

        func provide(branch: String, base: String?, in projectRoot: String) throws -> ProvidedWorktree {
            lock.withLock { asked.append(Request(branch: branch, base: base, root: projectRoot)) }
            let placed = try outcome.get()
            try FileManager.default.createDirectory(atPath: placed.path, withIntermediateDirectories: true)
            return placed
        }
    }

    private func newWorktree(_ name: String = "feat-x", created: Bool = true) -> ProvidedWorktree {
        ProvidedWorktree(path: root.appendingPathComponent(".worktrees/\(name)").path, created: created)
    }

    private func server(_ worktrees: any WorktreeProvisioning, knownProjects: KnownProjectsFile? = nil) -> MCPServer {
        MCPServer(workspaceRoot: root.path, inboxStore: inbox, environment: ["LINKC_AGENT": "claude"],
                  ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                  usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none,
                  knownProjects: knownProjects ?? KnownProjectsFile(url: root.appendingPathComponent("projects.json")),
                  worktrees: worktrees)
    }

    private func call(_ server: MCPServer, _ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        // A refusal the store raises while the task is made comes back as a protocol error, not a tool result.
        if let failure = json["error"] as? [String: Any] { return (failure["message"] as? String ?? "", true) }
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    private func delegate(_ server: MCPServer, _ extra: [String: Any] = [:]) throws -> (text: String, isError: Bool) {
        try call(server, "linkc_delegate_task", ["to": "codex", "prompt": "Implement it"].merging(extra) { $1 })
    }

    private func assertNothingQueued(_ placed: ProvidedWorktree? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try inbox.openTasks().isEmpty, "the delegator's inbox holds no task", file: file, line: line)
        XCTAssertTrue(try inbox.sentTasks().isEmpty, "no sent-task record was made", file: file, line: line)
        if let placed {
            XCTAssertTrue(try InboxStore(workspaceRoot: placed.path).openTasks().isEmpty, "the worktree's inbox holds no task", file: file, line: line)
        }
    }

    // MARK: - Where the task goes

    func testTheTaskIsCreatedInTheWorktreesInboxAndTheDelegatorTracksItThere() throws {
        let placed = newWorktree()
        let fake = FakeWorktrees(.success(placed))
        let server = server(fake)

        let result = try delegate(server, ["worktree": "feat/x"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(fake.requests, [.init(branch: "feat/x", base: nil, root: root.path)])
        let task = try XCTUnwrap(InboxStore(workspaceRoot: placed.path).openTasks().first)
        XCTAssertEqual(task.worktreePath, placed.path)
        XCTAssertEqual(task.fromProject, root.path, "the worktree's inbox knows which project sent it")
        XCTAssertEqual(task.state, .queued)
        XCTAssertTrue(try inbox.openTasks().isEmpty, "the project's own inbox holds no copy")
        let sent = try XCTUnwrap(inbox.sentTasks().first)
        XCTAssertEqual(sent.taskId, task.id)
        XCTAssertEqual(sent.project, ProjectPath.canonical(placed.path))
        XCTAssertEqual(sent.fromAgent, .claude)
        XCTAssertEqual(sent.toAgent, .codex)
        XCTAssertEqual(sent.open, true, "open until its report or end has gone home")
        XCTAssertTrue(result.text.contains(task.shortId) && result.text.contains(placed.path), result.text)
        XCTAssertTrue(result.text.contains("new worktree"), result.text)
    }

    func testGetTaskShowsTheWorktreeToTheDelegator() throws {
        let placed = newWorktree()
        let server = server(FakeWorktrees(.success(placed)))
        _ = try delegate(server, ["worktree": "feat/x"])
        let task = try XCTUnwrap(InboxStore(workspaceRoot: placed.path).openTasks().first)

        let shown = try call(server, "linkc_get_task", ["task_id": task.id])

        XCTAssertFalse(shown.isError, shown.text)
        XCTAssertTrue(shown.text.contains("- **Worktree:** \(placed.path)"), shown.text)
    }

    func testAnExistingWorktreeIsSaidToBeExisting() throws {
        let server = server(FakeWorktrees(.success(newWorktree(created: false))))

        let result = try delegate(server, ["worktree": "feat/x"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("existing worktree"), result.text)
    }

    func testBaseIsPassedOnAsTheStartPoint() throws {
        let fake = FakeWorktrees(.success(newWorktree()))

        let result = try delegate(server(fake), ["worktree": "feat/x", "base": "origin/main"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(fake.requests, [.init(branch: "feat/x", base: "origin/main", root: root.path)])
    }

    func testWithoutWorktreeTheTaskStaysInTheProjectAndNothingIsProvisioned() throws {
        let fake = FakeWorktrees(.failure(LinkCError.process("must not be asked")))

        let result = try delegate(server(fake))

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(fake.requests.isEmpty)
        let task = try XCTUnwrap(inbox.openTasks().first)
        XCTAssertNil(task.worktreePath)
        XCTAssertTrue(try inbox.sentTasks().isEmpty)
    }

    func testWithAProjectTheWorktreeIsMadeInThatProject() throws {
        let other = root.appendingPathComponent("other-project")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let known = KnownProjectsFile(url: root.appendingPathComponent("projects.json"))
        try known.write([KnownProject(path: ProjectPath.canonical(other.path), sessions: [])])
        let placed = ProvidedWorktree(path: other.appendingPathComponent(".worktrees/feat-x").path, created: true)
        let fake = FakeWorktrees(.success(placed))

        let result = try delegate(server(fake, knownProjects: known), ["worktree": "feat/x", "project": "other-project"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(fake.requests.map(\.root), [ProjectPath.canonical(other.path)])
        XCTAssertEqual(try InboxStore(workspaceRoot: placed.path).openTasks().count, 1)
        XCTAssertTrue(try InboxStore(workspaceRoot: other.path).openTasks().isEmpty)
    }

    // MARK: - Leases

    func testFileLeasesAreKeptPerWorktree() throws {
        _ = try inbox.createTask(from: .claude, to: .agy, prompt: "Edit in the root", files: ["Sources/A.swift"])
        let placed = newWorktree()
        let server = server(FakeWorktrees(.success(placed)))

        let first = try delegate(server, ["worktree": "feat/x", "files": ["Sources/A.swift"]])
        XCTAssertFalse(first.isError, "the root's lease is on another checkout of the file: \(first.text)")

        let second = try call(server, "linkc_delegate_task", [
            "to": "agy", "prompt": "Edit it too", "worktree": "feat/x", "files": ["Sources/A.swift"]])
        XCTAssertTrue(second.isError, "two agents leasing one file of one worktree conflict: \(second.text)")
        XCTAssertEqual(try InboxStore(workspaceRoot: placed.path).openTasks().count, 1)
    }

    // MARK: - Refusals, all before anything is queued

    func testAProvisioningRefusalIsReportedAndNothingIsQueued() throws {
        let refusal = WorktreeRefusal.branchInProjectRoot(branch: "main", root: root.path)
        let placed = newWorktree()

        let result = try delegate(server(FakeWorktrees(.failure(refusal))), ["worktree": "main"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("project root"), result.text)
        try assertNothingQueued(placed)
    }

    func testAGitFailureIsReportedWithGitsWords() throws {
        let failure = WorktreeRefusal.gitFailed(command: "git worktree add", status: 128, stderr: "fatal: invalid reference: nope")

        let result = try delegate(server(FakeWorktrees(.failure(failure))), ["worktree": "feat/x", "base": "nope"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("fatal: invalid reference: nope"), result.text)
        try assertNothingQueued()
    }

    func testBaseWithoutWorktreeIsRefusedBeforeAnythingHappens() throws {
        let fake = FakeWorktrees(.success(newWorktree()))

        let result = try delegate(server(fake), ["base": "main"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("base") && result.text.contains("worktree"), result.text)
        XCTAssertTrue(fake.requests.isEmpty)
        try assertNothingQueued()
    }

    func testAnEmptyOrNonStringWorktreeIsRefusedBeforeAnythingHappens() throws {
        let fake = FakeWorktrees(.success(newWorktree()))
        let server = server(fake)

        let empty = try delegate(server, ["worktree": "  "])
        let number = try delegate(server, ["worktree": 7])
        let base = try delegate(server, ["worktree": "feat/x", "base": ["main"]])

        for result in [empty, number, base] {
            XCTAssertTrue(result.isError, result.text)
        }
        XCTAssertTrue(empty.text.contains("worktree"), empty.text)
        XCTAssertTrue(number.text.contains("worktree must be a string"), number.text)
        XCTAssertTrue(base.text.contains("base must be a string"), base.text)
        XCTAssertTrue(fake.requests.isEmpty)
        try assertNothingQueued()
    }

    func testAnAskCannotTakeAWorktree() throws {
        let fake = FakeWorktrees(.success(newWorktree()))
        let known = KnownProjectsFile(url: root.appendingPathComponent("projects.json"))
        let other = root.appendingPathComponent("other-project")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try known.write([KnownProject(path: ProjectPath.canonical(other.path), sessions: [])])

        let result = try call(server(fake, knownProjects: known), "linkc_ask", [
            "project": "other-project", "question": "What is it?", "to": "codex", "worktree": "feat/x"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("worktree"), result.text)
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testAVerifyBranchThatIsNotTheWorktreeIsRefusedBeforeProvisioning() throws {
        let fake = FakeWorktrees(.success(newWorktree()))
        let sha = String(repeating: "a", count: 40)

        let result = try delegate(server(fake), [
            "worktree": "feat/right",
            "verify": ["branch": "feat/wrong", "base_sha": sha, "command": "true", "test_paths": ["README.md"]]])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("verify.branch") && result.text.contains("feat/wrong") && result.text.contains("feat/right"), result.text)
        XCTAssertTrue(fake.requests.isEmpty, "a refused request must not leave a worktree behind")
        try assertNothingQueued()
    }

    func testARequestRefusedForAnotherReasonLeavesNoWorktreeBehind() throws {
        let fake = FakeWorktrees(.success(newWorktree()))

        let result = try call(server(fake), "linkc_delegate_task", ["to": "nonesuch", "prompt": "Do it", "worktree": "feat/x"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(fake.requests.isEmpty, "the worktree is made only once the rest of the request has passed")
    }

    func testAWorktreeThatIsTheCallersOwnFolderIsRefused() throws {
        let own = ProvidedWorktree(path: root.path, created: false)

        let result = try delegate(server(FakeWorktrees(.success(own))), ["worktree": "feat/x"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("this very folder") || result.text.contains("own folder"), result.text)
        try assertNothingQueued()
    }

    // MARK: - The tool's description

    func testTheToolSchemaDescribesWorktreeAndBase() throws {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let response = try XCTUnwrap(server(FakeWorktrees(.success(newWorktree()))).handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let tools = try XCTUnwrap((json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let delegate = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_delegate_task" })
        let props = try XCTUnwrap((delegate["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])

        let worktree = try XCTUnwrap((props["worktree"] as? [String: Any])?["description"] as? String)
        let base = try XCTUnwrap((props["base"] as? [String: Any])?["description"] as? String)
        XCTAssertTrue(worktree.contains(".worktrees"), worktree)
        XCTAssertTrue(base.contains("HEAD"), base)
        // Where it goes and what is refused are the main worktree's and the caller's folder's, not "the project root".
        XCTAssertTrue(worktree.contains("<main worktree>/.worktrees"), worktree)
        XCTAssertFalse(worktree.contains("<project>/.worktrees"), worktree)
        XCTAssertTrue(worktree.contains("main worktree or in the folder you call from"), worktree)
        XCTAssertTrue(worktree.contains("bare repository"), worktree)
        XCTAssertFalse(worktree.contains("project root"), worktree)
        XCTAssertTrue(base.contains("HEAD of the folder you call from"), base)
        XCTAssertFalse(base.contains("project root"), base)
        XCTAssertTrue((delegate["description"] as? String ?? "").contains("worktree"))
    }

    // MARK: - A refusal the task's own text or settings earn leaves nothing behind

    /// Every one of these is refused when the task is recorded, which is after a worktree would have been made.
    private func assertRefusedBeforeAnyWorktree(
        _ arguments: [String: Any], mentioning phrase: String, using fake: FakeWorktrees? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let fake = fake ?? FakeWorktrees(.success(newWorktree()))

        let result = try delegate(server(fake), ["worktree": "feat/x"].merging(arguments) { $1 })

        XCTAssertTrue(result.isError, result.text, file: file, line: line)
        XCTAssertTrue(result.text.contains(phrase), "\(phrase): \(result.text)", file: file, line: line)
        XCTAssertEqual(fake.requests, [], "a worktree was provisioned for a request that is refused", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newWorktree().path), file: file, line: line)
        try assertNothingQueued(newWorktree(), file: file, line: line)
    }

    func testAPromptThatBeginsWithAFrameMarkerMakesNoWorktree() throws {
        try assertRefusedBeforeAnyWorktree(["prompt": "[linkC task 12345678] do it"], mentioning: "prompt")
    }

    func testAPromptWithNothingLeftOnceMadeSafeMakesNoWorktree() throws {
        try assertRefusedBeforeAnyWorktree(["prompt": "\u{1B}\u{7}"], mentioning: "prompt")
    }

    func testAContextThatIsTooLongMakesNoWorktree() throws {
        try assertRefusedBeforeAnyWorktree(
            ["context": String(repeating: "x", count: TaskRecord.briefFieldLimit + 1)], mentioning: "context")
    }

    func testAnOutputFormatThatIsTooLongMakesNoWorktree() throws {
        try assertRefusedBeforeAnyWorktree(
            ["output_format": String(repeating: "x", count: TaskRecord.briefFieldLimit + 1)], mentioning: "output format")
    }

    func testAContextThatBeginsWithAFrameMarkerMakesNoWorktree() throws {
        try assertRefusedBeforeAnyWorktree(["context": "[linkC notice] hello"], mentioning: "context")
    }

    /// The caller already holds a chain of tasks two deep, so a task it delegates would be a third hop.
    func testATaskPastTheHopLimitMakesNoWorktree() throws {
        let fake = FakeWorktrees(.success(newWorktree()))
        let held = try inbox.createTask(from: .claude, to: .claude, prompt: "held", files: [], hop: 2)
        try inbox.markTaskDelivered(taskId: held.id, sessionId: "S-caller")
        let server = MCPServer(
            workspaceRoot: root.path, inboxStore: inbox, environment: ["LINKC_AGENT": "claude", "LINKC_SESSION": "S-caller"],
            ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
            usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none,
            knownProjects: KnownProjectsFile(url: root.appendingPathComponent("projects.json")), worktrees: fake)

        let result = try delegate(server, ["worktree": "feat/x"])

        XCTAssertTrue(result.isError, result.text)
        XCTAssertEqual(fake.requests, [], "a worktree was provisioned for a request past the hop limit")
        XCTAssertEqual(try inbox.openTasks().count, 1, "only the task it already held")
    }

    func testAVerifyTimeoutOutOfRangeMakesNoWorktree() throws {
        let (repo, head) = try makeRepo()
        try runGit(["branch", "feat/x"], in: repo)
        for timeout in [0, 3601] {
            let fake = FakeWorktrees(.success(newWorktree()))
            let store = InboxStore(workspaceRoot: repo.path)
            inbox = store
            let server = MCPServer(
                workspaceRoot: repo.path, inboxStore: store, environment: ["LINKC_AGENT": "claude"],
                ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none,
                knownProjects: KnownProjectsFile(url: root.appendingPathComponent("projects.json")), worktrees: fake)

            let result = try delegate(server, [
                "worktree": "feat/x",
                "verify": ["branch": "feat/x", "base_sha": head, "command": "true", "test_paths": ["README.md"],
                           "timeout_seconds": timeout]])

            XCTAssertTrue(result.isError, "\(timeout): \(result.text)")
            XCTAssertTrue(result.text.contains("timeout_seconds"), result.text)
            XCTAssertEqual(fake.requests, [], "a worktree was provisioned for a verify timeout of \(timeout)")
            XCTAssertTrue(try store.openTasks().isEmpty)
        }
    }

    /// The worktree's folder is served only through the delegator's record of the task, so a task made there when
    /// that record cannot be written would sit in a folder nothing looks at. It is cancelled, and the delegator told.
    func testATaskWhoseRecordCannotBeWrittenIsCancelledNotLeftInTheWorktree() throws {
        let placed = newWorktree()
        // The project has no inbox yet, so reading it needs no lock; writing it does, and its lock file is a folder.
        let lockPath = root.appendingPathComponent(".linkc/.inbox.lock")
        try FileManager.default.createDirectory(at: lockPath, withIntermediateDirectories: true)

        let result = try delegate(server(FakeWorktrees(.success(placed))), ["worktree": "feat/x"])

        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("cancelled"), "says what became of the task: \(result.text)")
        let tasks = try InboxStore(workspaceRoot: placed.path).load().tasks
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.state, .cancelled, "the task is not left queued in a folder nothing serves")
        XCTAssertTrue(tasks.first?.cancelReason?.contains("could not record") == true, tasks.first?.cancelReason ?? "")
        XCTAssertTrue(try InboxStore(workspaceRoot: placed.path).openTasks().isEmpty)
    }

    /// An identical open task in the worktree is returned by `createTask` as it is: a retry that cannot record it
    /// did not make it, so it must not cancel what is already under way there.
    func testARetryThatCannotRecordTheTaskLeavesTheTaskAlreadyUnderWayAlone() throws {
        let placed = newWorktree()
        let worktreeInbox = InboxStore(workspaceRoot: placed.path)
        let underWay = try worktreeInbox.createTask(
            from: .claude, to: .codex, prompt: "Implement it", files: [],
            fromProject: ProjectPath.canonical(root.path), worktreePath: placed.path)
        try worktreeInbox.markTaskDelivered(taskId: underWay.id, sessionId: "W1")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".linkc/.inbox.lock"), withIntermediateDirectories: true)

        let result = try delegate(server(FakeWorktrees(.success(placed))), ["worktree": "feat/x"])

        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains(underWay.shortId) || result.text.contains(underWay.id), result.text)
        XCTAssertFalse(result.text.contains("so it was cancelled"), "it must not claim to have cancelled it: \(result.text)")
        let tasks = try worktreeInbox.load().tasks
        XCTAssertEqual(tasks.map(\.id), [underWay.id], "no second task was made")
        XCTAssertEqual(tasks.first?.state, .delivered, "the task under way was not cancelled")
        XCTAssertNil(tasks.first?.cancelReason)
    }

    // MARK: - Real git

    private func makeRepo() throws -> (url: URL, head: String) {
        let repo = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)
        return (repo, try runGit(["rev-parse", "HEAD"], in: repo))
    }

    private func realServer(project: URL) -> MCPServer {
        let store = InboxStore(workspaceRoot: project.path)
        inbox = store
        return MCPServer(workspaceRoot: project.path, inboxStore: store, environment: ["LINKC_AGENT": "claude"],
                         ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                         usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none)
    }

    func testRealGitMakesTheWorktreeAndTheTaskRunsThere() throws {
        let (repo, head) = try makeRepo()
        let server = realServer(project: repo)

        let result = try delegate(server, ["worktree": "feat/new-thing"])

        XCTAssertFalse(result.isError, result.text)
        let worktree = ProjectPath.canonical(repo.appendingPathComponent(".worktrees/feat-new-thing").path)
        XCTAssertEqual(try runGit(["rev-parse", "HEAD"], in: URL(fileURLWithPath: worktree)), head)
        let task = try XCTUnwrap(InboxStore(workspaceRoot: worktree).openTasks().first)
        XCTAssertEqual(task.worktreePath, worktree)
        let shown = try call(server, "linkc_get_task", ["task_id": task.id])
        XCTAssertTrue(shown.text.contains(worktree), shown.text)
    }

    func testRealGitARefusedBaseMakesNeitherAWorktreeNorATask() throws {
        let (repo, _) = try makeRepo()

        let result = try delegate(realServer(project: repo), ["worktree": "feat/bad-base", "base": "nonexistent-ref-xyz"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("nonexistent-ref-xyz"), result.text)
        XCTAssertTrue(try inbox.openTasks().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".worktrees/feat-bad-base").path))
    }

    func testRealGitANonRepositoryIsRefused() throws {
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let result = try delegate(realServer(project: plain), ["worktree": "feat/x"])

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("not a git repository"), result.text)
        XCTAssertTrue(try inbox.openTasks().isEmpty)
    }

    /// The tests the worker must pass are committed on the branch, so the branch exists before the worktree does:
    /// `verify` is checked in the project, and the task it makes is a gated one in the worktree.
    func testRealGitAVerifiedTaskForAnExistingBranchGetsItsWorktree() throws {
        let (repo, head) = try makeRepo()
        try runGit(["branch", "feat/verified"], in: repo)
        let server = realServer(project: repo)

        let result = try delegate(server, [
            "worktree": "feat/verified",
            "verify": ["branch": "feat/verified", "base_sha": head, "command": "true", "test_paths": ["README.md"]]])

        XCTAssertFalse(result.isError, result.text)
        let worktree = ProjectPath.canonical(repo.appendingPathComponent(".worktrees/feat-verified").path)
        let task = try XCTUnwrap(InboxStore(workspaceRoot: worktree).openTasks().first)
        XCTAssertEqual(task.verification?.branch, "feat/verified")
        XCTAssertEqual(task.state, .gating)
    }

    /// A worker in a worktree delegates too: its worktrees go beside its own, under the repository's main
    /// checkout, and the branch the main checkout holds is not one it can be handed.
    func testRealGitADelegationFromInsideAWorktreeMakesTheWorktreeBesideItAndRefusesTheMainBranch() throws {
        let (repo, _) = try makeRepo()
        let callerFolder = repo.appendingPathComponent(".worktrees/feat-x")
        try runGit(["worktree", "add", "-q", "-b", "feat/x", callerFolder.path, "HEAD"], in: repo)
        let server = realServer(project: callerFolder)

        let made = try delegate(server, ["worktree": "feat/y"])
        let refused = try delegate(server, ["worktree": "main"])

        XCTAssertFalse(made.isError, made.text)
        let beside = ProjectPath.canonical(repo.appendingPathComponent(".worktrees/feat-y").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: beside))
        XCTAssertNotNil(try InboxStore(workspaceRoot: beside).openTasks().first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: callerFolder.appendingPathComponent(".worktrees").path))
        XCTAssertTrue(refused.isError, refused.text)
        XCTAssertTrue(refused.text.contains("main worktree"), refused.text)
        XCTAssertEqual(try inbox.openTasks().count, 0, "nothing queued in the caller's own folder")
    }
}
