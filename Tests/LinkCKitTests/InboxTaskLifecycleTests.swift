import XCTest
@testable import LinkCKit

final class InboxTaskLifecycleTests: XCTestCase {
    var tempDir: URL!
    var store: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-task-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = InboxStore(workspaceRoot: tempDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testCreateTaskStoresQueuedRecordWithLease() throws {
        let before = Date()
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Build parser", files: ["Sources/P.swift"])
        XCTAssertEqual(task.state, .queued)
        XCTAssertEqual(task.fromAgent, .claude)
        XCTAssertEqual(task.toAgent, .codex)
        XCTAssertEqual(task.files, ["Sources/P.swift"])
        XCTAssertEqual(task.hop, 0)
        XCTAssertGreaterThanOrEqual(task.leaseExpiresAt.timeIntervalSince(before), TaskRecord.leaseDuration - 1)
        XCTAssertEqual(try store.load().tasks.count, 1)
        XCTAssertEqual(try store.task(id: task.id)?.id, task.id)
    }

    func testCreateTaskIsIdempotentForSameAssigneeAndPrompt() throws {
        let a = try store.createTask(from: .claude, to: .codex, prompt: "Same brief", files: [])
        let b = try store.createTask(from: .claude, to: .codex, prompt: "Same brief", files: [])
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(try store.load().tasks.count, 1)
    }

    func testCreateTaskRefusesLeaseConflictAndForceOverrides() throws {
        let holder = try store.createTask(from: .claude, to: .codex, prompt: "Own Auth", files: ["Auth.swift", "Other.swift"])
        XCTAssertThrowsError(try store.createTask(from: .claude, to: .cursor, prompt: "Also Auth", files: ["Auth.swift"])) { error in
            guard case InboxError.leaseConflict(let holders) = error else { return XCTFail("Expected leaseConflict, got \(error)") }
            XCTAssertEqual(holders.map(\.id), [holder.id])
        }
        // Same assignee on the same files queues behind
        XCTAssertNoThrow(try store.createTask(from: .claude, to: .codex, prompt: "More Auth", files: ["Auth.swift"]))
        // force overrides
        let forced = try store.createTask(from: .claude, to: .cursor, prompt: "Also Auth", files: ["Auth.swift"], force: true)
        XCTAssertEqual(forced.toAgent, .cursor)
    }

    func testTerminalTasksReleaseLease() throws {
        let holder = try store.createTask(from: .claude, to: .codex, prompt: "Own Auth", files: ["Auth.swift"])
        try store.cancelTask(taskId: holder.id, reason: "test")
        XCTAssertNoThrow(try store.createTask(from: .claude, to: .cursor, prompt: "Also Auth", files: ["Auth.swift"]))
    }

    func testCreateTaskRejectsFramedPromptAndHopLimit() throws {
        XCTAssertThrowsError(try store.createTask(from: .claude, to: .codex, prompt: "[linkC task abcd1234 from Claude]\nx", files: [])) {
            XCTAssertEqual($0 as? InboxError, .framedBody(field: "prompt"))
        }
        XCTAssertThrowsError(try store.createTask(from: .claude, to: .codex, prompt: "ok", files: [], hop: 3)) {
            XCTAssertEqual($0 as? InboxError, .hopLimit(3))
        }
    }

    func testHappyPathTransitionsStampDates() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "sess-1")
        var t = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(t.state, .delivered)
        XCTAssertEqual(t.assigneeSessionId, "sess-1")
        XCTAssertNotNil(t.deliveredAt)

        let leaseBefore = t.leaseExpiresAt
        try store.markTaskStarted(taskId: task.id)
        t = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(t.state, .started)
        XCTAssertNotNil(t.startedAt)
        XCTAssertGreaterThanOrEqual(t.leaseExpiresAt, leaseBefore)

        try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "Shipped", commits: ["abc123"]))
        t = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(t.state, .reported)
        try store.acceptUnverified(taskId: task.id)
        t = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(t.state, .done)
        XCTAssertEqual(t.report?.summary, "Shipped")
        XCTAssertNotNil(t.finishedAt)
    }

    func testCompleteWithFailedStatusSetsFailedState() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "s")
        try store.reportTask(taskId: task.id, report: TaskReport(status: "failed", summary: "Build broke"))
        try store.acceptUnverified(taskId: task.id)
        XCTAssertEqual(try store.task(id: task.id)?.state, .failed)
    }

    func testIllegalTransitionsThrow() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        XCTAssertThrowsError(try store.markTaskStarted(taskId: task.id)) {
            XCTAssertEqual($0 as? InboxError, .illegalTransition(taskId: task.id, from: .queued, to: .started))
        }
        try store.cancelTask(taskId: task.id, reason: "nah")
        XCTAssertThrowsError(try store.markTaskDelivered(taskId: task.id, sessionId: "s"))
        XCTAssertThrowsError(try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "x")))
        XCTAssertNil(try store.task(id: "missing"))
        XCTAssertThrowsError(try store.markTaskStarted(taskId: "missing")) {
            XCTAssertEqual($0 as? InboxError, .taskNotFound("missing"))
        }
    }

    func testCompleteRejectsEmptySummary() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "s")
        XCTAssertThrowsError(try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "   "))) {
            XCTAssertEqual($0 as? InboxError, .emptySummary)
        }
    }

    func testOpenTasksFiltersByAssigneeAndOrdersOldestFirst() throws {
        let a = try store.createTask(from: .claude, to: .codex, prompt: "A", files: [])
        let b = try store.createTask(from: .claude, to: .cursor, prompt: "B", files: [])
        let c = try store.createTask(from: .agy, to: .codex, prompt: "C", files: [])
        try store.cancelTask(taskId: b.id, reason: "x")
        XCTAssertEqual(try store.openTasks().map(\.id), [a.id, c.id])
        XCTAssertEqual(try store.openTasks(for: .codex).map(\.id), [a.id, c.id])
        XCTAssertEqual(try store.openTasks(for: .cursor), [])
    }

    func testExpireAndUnreportedFlag() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        try store.markUnreportedTurnEndNotified(taskId: task.id)
        XCTAssertTrue(try XCTUnwrap(store.task(id: task.id)).unreportedTurnEndNotified)
        try store.expireTask(taskId: task.id, reason: "workspace missing")
        let t = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(t.state, .expired)
        XCTAssertEqual(t.cancelReason, "workspace missing")
    }

    func testTerminalTasksOlderThan24hArePrunedOnSave() throws {
        var inbox = Inbox(workspacePath: tempDir.path)
        let old = Date().addingTimeInterval(-26 * 3600)
        inbox.tasks = [
            TaskRecord(id: "old-done", fromAgent: .claude, toAgent: .codex, prompt: "x", state: .done, createdAt: old, finishedAt: old),
            TaskRecord(id: "old-open", fromAgent: .claude, toAgent: .codex, prompt: "y", state: .started, createdAt: old),
            TaskRecord(id: "new-done", fromAgent: .claude, toAgent: .codex, prompt: "z", state: .done, finishedAt: Date())
        ]
        try store.saveRaw(inbox)
        let ids = Set(try store.load().tasks.map(\.id))
        XCTAssertEqual(ids, ["old-open", "new-done"])
    }

    // MARK: - Lookup by id or prefix

    func testTaskMatchingAcceptsTheFullIdOrAUniquePrefixOfAtLeastEightCharacters() throws {
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Build", files: [])
        _ = try store.createTask(from: .claude, to: .cursor, prompt: "Other", files: [])

        XCTAssertEqual(try store.task(matching: task.id)?.id, task.id, "exact id")
        XCTAssertEqual(try store.task(matching: task.shortId)?.id, task.id, "8-character prefix")
        XCTAssertEqual(try store.task(matching: task.shortId.lowercased())?.id, task.id, "lowercase prefix")
        XCTAssertNil(try store.task(matching: String(task.id.prefix(7))), "a prefix shorter than 8 characters matches nothing")
        XCTAssertNil(try store.task(matching: "ZZZZZZZZ"), "no task has this prefix")
    }

    func testTaskMatchingRejectsAnAmbiguousPrefix() throws {
        let one = "ABCDEF12-0000-4000-8000-000000000001", two = "ABCDEF12-0000-4000-8000-000000000002"
        var inbox = Inbox(workspacePath: tempDir.path)
        inbox.tasks = [
            TaskRecord(id: one, fromAgent: .claude, toAgent: .codex, prompt: "One"),
            TaskRecord(id: two, fromAgent: .claude, toAgent: .cursor, prompt: "Two"),
        ]
        try store.saveRaw(inbox)

        XCTAssertThrowsError(try store.task(matching: "abcdef12")) { error in
            XCTAssertEqual(error as? InboxError, .ambiguousTaskId(prefix: "abcdef12", matches: [one, two]))
        }
        XCTAssertEqual(try store.task(matching: two)?.prompt, "Two", "the full id is never ambiguous")
    }

    func testCreateTaskRecordsTheTier() throws {
        let task = try store.createTask(from: .claude, to: .codex, tier: .light, prompt: "Rename a file", files: [])
        XCTAssertEqual(try store.task(id: task.id)?.tier, .light)
    }

    func testATaskRowWrittenBeforeTiersStillDecodes() throws {
        // A pre-tier row: every field the old binary wrote, and no `tier`. The inbox must load it,
        // because `loadUnlocked` throws on a decode error and would take the whole file down.
        // The store keeps its file at `<workspace>/.linkc/inbox.json`.
        let linkcDir = tempDir.appendingPathComponent(".linkc", isDirectory: true)
        try FileManager.default.createDirectory(at: linkcDir, withIntermediateDirectories: true)
        let json = """
        {"version":2,"workspacePath":"\(tempDir.path)","updatedAt":"2000-01-01T00:00:00Z","messages":[],"agentLimits":[],
         "tasks":[{"id":"11111111-2222-3333-4444-555555555555","fromAgent":"claude","toAgent":"codex",
         "prompt":"Legacy","files":[],"state":"queued","hop":0,"createdAt":"2000-01-01T00:00:00Z","leaseExpiresAt":"2100-01-01T00:00:00Z",
         "unreportedTurnEndNotified":false}]}
        """
        try json.write(to: linkcDir.appendingPathComponent("inbox.json"), atomically: true, encoding: .utf8)
        let loaded = try XCTUnwrap(try store.task(id: "11111111-2222-3333-4444-555555555555"))
        XCTAssertNil(loaded.tier, "A pre-tier row has no tier, and that is not an error")
        XCTAssertEqual(loaded.state, .queued)
    }
}
