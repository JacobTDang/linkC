import XCTest
@testable import LinkCKit

/// What the delegating project's record of a sent task remembers beyond where it went: the agents on either
/// end, whether the task is still open, and whether it was lost with the folder it was sent to. The sweep
/// reads these to tell a task that vanished with its worktree from one that had finished before it was removed.
final class SentTaskRecordTests: XCTestCase {
    private var tempDir: URL!
    private var inbox: InboxStore!
    private let taskId = "0AF83A49-84AF-4FA1-980A-F6E2B40DA777"

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-sent-record-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        inbox = InboxStore(workspaceRoot: tempDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func recordSent(from: AgentKind? = .claude, to: AgentKind? = .codex, open: Bool? = true) throws {
        try inbox.recordSent(SentTask(taskId: taskId, project: "/p/.worktrees/feat-x", fromSessionId: "S1",
                                      fromAgent: from, toAgent: to, open: open))
    }

    // MARK: - On disk

    func testARecordWrittenBeforeTheseFieldsExistedStillReads() throws {
        try recordSent()
        let path = tempDir.appendingPathComponent(".linkc/inbox.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        var sent = try XCTUnwrap(json["sentTasks"] as? [[String: Any]])
        for key in ["fromAgent", "toAgent", "open", "lostAt", "replaced"] { sent[0].removeValue(forKey: key) }
        json["sentTasks"] = sent
        try JSONSerialization.data(withJSONObject: json).write(to: path)

        let read = try XCTUnwrap(inbox.sentTasks().first)

        XCTAssertEqual(read.taskId, taskId)
        XCTAssertNil(read.fromAgent)
        XCTAssertNil(read.toAgent)
        XCTAssertNil(read.open)
        XCTAssertFalse(read.isOpen, "a record that does not say is closed: it raises no alarm")
        XCTAssertNil(read.lostAt)
        XCTAssertNil(read.replaced)
    }

    func testAFreshRecordWritesNoKeyForWhatIsNotKnownYet() throws {
        try recordSent(from: nil, to: nil, open: nil)
        let raw = try String(contentsOf: tempDir.appendingPathComponent(".linkc/inbox.json"), encoding: .utf8)

        for key in ["fromAgent", "toAgent", "\"open\"", "lostAt", "replaced"] {
            XCTAssertFalse(raw.contains(key), "\(key) is written only once known")
        }
    }

    // MARK: - Closed

    func testARecordIsOpenUntilItIsClosed() throws {
        try recordSent()

        XCTAssertEqual(try inbox.sentTasks().first?.open, true)
        XCTAssertTrue(try XCTUnwrap(inbox.sentTasks().first).isOpen)
    }

    func testClosingARecordIsRemembered() throws {
        try recordSent()

        XCTAssertTrue(try inbox.markSentClosed(taskId: taskId))

        XCTAssertEqual(try inbox.sentTasks().first?.open, false)
        XCTAssertFalse(try XCTUnwrap(inbox.sentTasks().first).isOpen)
    }

    func testClosingARecordTwiceWritesOnce() throws {
        try recordSent()
        _ = try inbox.markSentClosed(taskId: taskId)

        XCTAssertFalse(try inbox.markSentClosed(taskId: taskId), "nothing changed the second time")
    }

    func testClosingARecordThatSaysNothingOfItsStateChangesNothing() throws {
        try recordSent(open: nil)

        XCTAssertFalse(try inbox.markSentClosed(taskId: taskId))
        XCTAssertNil(try inbox.sentTasks().first?.open)
    }

    func testClosingNoRecordChangesNothing() throws {
        XCTAssertFalse(try inbox.markSentClosed(taskId: taskId))
        XCTAssertTrue(try inbox.sentTasks().isEmpty)
    }

    // MARK: - What is said of a folder that is gone

    func testAnOpenTaskInAGoneFolderIsSaidToBeGoneWithNoReportToCome() throws {
        let sent = SentTask(taskId: taskId, project: "/p/.worktrees/feat-x", open: true)

        XCTAssertTrue(sent.goneNotice.contains("/p/.worktrees/feat-x"), sent.goneNotice)
        XCTAssertTrue(sent.goneNotice.contains("no report will come"), sent.goneNotice)
    }

    func testALostTaskIsSaidToBeGoneWhateverItsStateWas() throws {
        let sent = SentTask(taskId: taskId, project: "/p/.worktrees/feat-x", open: false, lostAt: Date())

        XCTAssertTrue(sent.goneNotice.contains("no report will come"), sent.goneNotice)
    }

    func testAClosedTaskInAGoneFolderIsSaidToHaveFinishedBeforeTheFolderWasRemoved() throws {
        for open in [false, nil] as [Bool?] {
            let sent = SentTask(taskId: taskId, project: "/p/.worktrees/feat-x", open: open)

            XCTAssertTrue(sent.goneNotice.contains("/p/.worktrees/feat-x"), sent.goneNotice)
            XCTAssertTrue(sent.goneNotice.contains("removed after the task finished"), sent.goneNotice)
            XCTAssertFalse(sent.goneNotice.contains("no report will come"), "\(String(describing: open)): \(sent.goneNotice)")
        }
    }

    // MARK: - Lost

    func testALostTaskIsMarkedAndItsDelegatorIsToldOnce() throws {
        try recordSent()

        let outcome = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

        XCTAssertEqual(outcome, .told)
        XCTAssertNotNil(try inbox.sentTasks().first?.lostAt)
        let notice = try XCTUnwrap(inbox.load().messages.first)
        XCTAssertEqual(notice.kind, .completion)
        XCTAssertEqual(notice.fromAgent, .codex, "from the agent the task was for")
        XCTAssertEqual(notice.toAgent, .claude, "to the agent that delegated it")
        XCTAssertEqual(notice.taskId, taskId)
        XCTAssertNil(notice.toSessionId, "left to the delegator's usual routing, which falls back from a dead session")
        XCTAssertTrue(notice.prompt.contains("[linkC task 0AF83A49] failed — it is gone"), notice.prompt)
    }

    func testALostTaskIsNotToldAgain() throws {
        try recordSent()
        _ = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

        let again = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

        XCTAssertEqual(again, .alreadyLost)
        XCTAssertEqual(try inbox.load().messages.count, 1)
    }

    func testARecordWithNoAgentsIsMarkedLostButHasNobodyToTell() throws {
        try recordSent(from: nil, to: nil)

        let outcome = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

        XCTAssertEqual(outcome, .unaddressed)
        XCTAssertNotNil(try inbox.sentTasks().first?.lostAt)
        XCTAssertTrue(try inbox.load().messages.isEmpty)
    }

    /// A stuck or rerouted notice about the task also comes home as a completion line, and says nothing of its
    /// end: the task is still lost when its folder goes.
    func testAnEarlierNoticeAboutTheTaskDoesNotStandForItsEnd() throws {
        try recordSent()
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: taskId, body: "stuck — still working")

        let outcome = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

        XCTAssertEqual(outcome, .told)
        XCTAssertEqual(try inbox.load().messages.count, 2, "the earlier notice and the loss")
        XCTAssertEqual(try inbox.sentTasks().first?.open, true)
    }

    func testATaskThatFinishedIsNotLostWithItsFolderAndNobodyIsTold() throws {
        for open in [false, nil] as [Bool?] {
            try recordSent(open: open)

            let outcome = try inbox.markSentLost(taskId: taskId, body: "failed — it is gone")

            XCTAssertEqual(outcome, .closed, "\(String(describing: open))")
            XCTAssertNil(try inbox.sentTasks().first?.lostAt)
            XCTAssertTrue(try inbox.load().messages.isEmpty, "nothing told of a task whose report already came")
        }
    }

    func testLosingATaskNoRecordHoldsChangesNothing() throws {
        XCTAssertEqual(try inbox.markSentLost(taskId: taskId, body: "failed — it is gone"), .noRecord)
        XCTAssertTrue(try inbox.load().messages.isEmpty)
    }

    // MARK: - Reroute

    func testARerouteKeepsWhatTheRecordKnewAndNamesTheNewAgent() throws {
        try recordSent()
        let copy = UUID().uuidString

        XCTAssertTrue(try inbox.replaceSent(taskId: taskId, with: copy, toAgent: .agy))

        let record = try XCTUnwrap(inbox.sentTasks().first)
        XCTAssertEqual(record.taskId, copy)
        XCTAssertEqual(record.fromAgent, .claude)
        XCTAssertEqual(record.toAgent, .agy, "the copy is for another agent")
        XCTAssertEqual(record.fromSessionId, "S1")
    }

    func testARerouteCopyIsOpenWhateverTheOriginalWas() throws {
        try recordSent(open: false)
        let copy = UUID().uuidString

        XCTAssertTrue(try inbox.replaceSent(taskId: taskId, with: copy))

        XCTAssertEqual(try inbox.sentTasks().first?.open, true)
    }

    func testARerouteWithNoNewAgentKeepsTheOldOne() throws {
        try recordSent()

        XCTAssertTrue(try inbox.replaceSent(taskId: taskId, with: UUID().uuidString))

        XCTAssertEqual(try inbox.sentTasks().first?.toAgent, .codex)
    }
}
