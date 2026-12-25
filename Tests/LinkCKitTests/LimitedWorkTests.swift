import XCTest
@testable import LinkCKit

/// What a limited session's row says became of its work.
final class LimitedWorkTests: XCTestCase {
    private var folder: URL!
    private var inbox: InboxStore!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-limited-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        inbox = InboxStore(workspaceRoot: folder.path)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func limitedTask() throws -> TaskRecord {
        let task = try inbox.createTask(from: .claude, to: .codex, fromSessionId: "lead", prompt: "Draw it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        try inbox.markTaskStarted(taskId: task.id)
        try inbox.recordLimit(agent: .codex, reason: "limit", cooldown: 3600)
        return task
    }

    private func moved(_ task: TaskRecord) throws -> TaskRecord {
        try inbox.cancelTask(taskId: task.id, reason: "rerouted")
        let copy = try inbox.createTask(from: .claude, to: .agy, fromSessionId: "lead", prompt: "Draw it", files: [], hop: 1, force: true)
        try inbox.markRerouted(taskId: task.id, to: copy.id)
        return copy
    }

    private func words(_ role: SessionRole? = .manager) throws -> String? {
        LimitedWork.words(for: "worker", agent: .codex, in: try inbox.load(), role: { $0 == "lead" ? role : nil })
    }

    private func deliverEveryLine() throws {
        for message in try inbox.load().messages where message.status == .queued { try inbox.markMessageDelivered(id: message.id) }
    }

    func testAMovedTaskNamesTheAgentThatHasIt() throws {
        _ = try moved(limitedTask())
        XCTAssertEqual(try words(), "moved to agy")
    }

    /// The manager stopped the copy: the work is in its hands, not the other agent's.
    func testAMovedTaskItsManagerCancelledSaysTheManagerWasTold() throws {
        let copy = try moved(limitedTask())
        try inbox.tellDelegator(taskId: copy.id, body: "moved")
        try deliverEveryLine()
        try inbox.cancelTask(taskId: copy.id, reason: "I will do it")
        XCTAssertEqual(try words(), "manager told")
    }

    func testItSaysToldOnlyOnceTheLineHasReachedTheTerminal() throws {
        let task = try limitedTask()
        XCTAssertNil(try words())
        try inbox.tellDelegator(taskId: task.id, body: "stopped")
        XCTAssertNil(try words(), "still queued")
        try deliverEveryLine()
        XCTAssertEqual(try words(), "manager told")
        XCTAssertEqual(try words(.orchestrator), "orchestrator told")
        XCTAssertEqual(try words(nil), "sender told")
    }

    func testASessionWithNoTaskOrNoLimitSaysNothing() throws {
        XCTAssertNil(LimitedWork.words(for: "other", agent: .codex, in: try inbox.load(), role: { _ in nil }))
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "Draw it", files: [])
        try inbox.markTaskDelivered(taskId: task.id, sessionId: "worker")
        XCTAssertNil(try words())
    }

    func testTheRowsStatusCarriesTheWords() {
        let status = SessionAttention.status(
            state: .error, stateChangedAt: Date(), turnStartedAt: Date(), lastSeen: nil, onScreen: false,
            rateLimited: true, limitedWork: "manager told", subagents: 0)
        XCTAssertEqual(status.text(now: Date()), "rate limited · manager told")
    }
}
