import XCTest
@testable import LinkCKit

/// What a silent turn leads to, and how the second one names the commits (spec 2026-12-15 §1).
final class UnreportedTurnEndTests: XCTestCase {
    private func task(_ state: TaskState, nudged: Bool = false, notified: Bool = false) -> TaskRecord {
        TaskRecord(
            id: "ABCDEF12-0000-4000-8000-000000000001", fromAgent: .claude, toAgent: .codex, prompt: "Build",
            state: state, startedAt: Date(timeIntervalSince1970: 1000), unreportedTurnEndNotified: notified,
            unreportedTurnEndNudgedAt: nudged ? Date(timeIntervalSince1970: 2000) : nil
        )
    }

    func testTheFirstSilentTurnNudgesTheWorkerAndTheSecondTellsTheDelegator() {
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.delivered)), .nudgeWorker)
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.started)), .nudgeWorker)
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.started, nudged: true)), .tellDelegator)
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.delivered, nudged: true)), .tellDelegator)
    }

    func testATaskWhoseDelegatorWasToldOrThatIsNotWithItsWorkerGetsNothing() {
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.started, nudged: true, notified: true)), .nothing)
        XCTAssertEqual(UnreportedTurnEnd.step(for: task(.started, notified: true)), .nothing,
                       "a row told under the old rule is not nudged after the fact")
        for state in [TaskState.gating, .queued, .reported, .done, .failed, .cancelled, .expired] {
            XCTAssertEqual(UnreportedTurnEnd.step(for: task(state)), .nothing, "\(state)")
        }
    }

    func testTheNudgeIsOneLineUnderTheTasksMarker() {
        XCTAssertEqual(
            UnreportedTurnEnd.nudge(for: task(.started)),
            "[linkC task ABCDEF12] Your turn ended with this task still open. If it is done, report with linkc_complete_task. If not, keep going."
        )
    }

    private let folder = "/work/app"

    private func log(_ count: Int, total: Int? = nil, branch: String? = "feat/x") -> Result<CommitLog, any Error> {
        let commits = (0..<count).map { GitCommit(sha: String(repeating: "\($0 + 1)", count: 40), subject: "c\($0 + 1)") }
        return .success(CommitLog(branch: branch, commits: commits, total: total ?? count))
    }

    /// "No commits" says where linkC looked: a worker committing on a branch in another folder is not seen here.
    func testNoCommitsNamesTheBranchAndFolderLookedIn() {
        XCTAssertEqual(UnreportedTurnEnd.commitSummary(log(0), folder: folder),
                       "No commits on feat/x in /work/app since it started.")
    }

    func testADetachedHeadIsNamedAsSuch() {
        XCTAssertEqual(UnreportedTurnEnd.commitSummary(log(0, branch: nil), folder: folder),
                       "No commits on a detached HEAD in /work/app since it started.")
    }

    func testCommitsAreListedWithSevenCharacterShasAndTheirSubjects() {
        let commits = [
            GitCommit(sha: "1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", subject: "feat(relay): nudge"),
            GitCommit(sha: "2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", subject: "test(relay): nudge"),
        ]
        XCTAssertEqual(
            UnreportedTurnEnd.commitSummary(.success(CommitLog(branch: "main", commits: commits, total: 2)), folder: folder),
            "Commits on main in /work/app since it started: 1111111 feat(relay): nudge; 2222222 test(relay): nudge."
        )
    }

    /// git hands back at most five commits and the count of all of them; the rest are counted.
    func testCommitsBeyondTheOnesListedAreCounted() {
        XCTAssertEqual(
            UnreportedTurnEnd.commitSummary(log(5, total: 8), folder: folder),
            "Commits on feat/x in /work/app since it started: 1111111 c1; 2222222 c2; 3333333 c3; 4444444 c4; 5555555 c5; +3 more."
        )
    }

    func testAllCommitsListedHaveNoMoreCount() {
        XCTAssertFalse(UnreportedTurnEnd.commitSummary(log(5), folder: folder).contains("more"))
    }

    func testAGitErrorIsNamedNotHidden() {
        let summary = UnreportedTurnEnd.commitSummary(.failure(LinkCError.process("fatal: not a git repository")), folder: folder)
        XCTAssertEqual(summary, "Commits in /work/app since it started could not be read: fatal: not a git repository.")
    }

    private let tail = "No commits on main in /work/app since it started. "
        + "linkc_get_task(\"ABCDEF12-0000-4000-8000-000000000001\") shows where it stands now, "
        + "or linkc_cancel_task(\"ABCDEF12-0000-4000-8000-000000000001\")."

    func testTheDelegatorLineNamesTheNudgeTheStateAndTheCommits() {
        let line = UnreportedTurnEnd.delegatorLine(
            worker: .codex, task: task(.started, nudged: true),
            commits: "No commits on main in /work/app since it started.", reason: .silentAfterNudge)
        XCTAssertEqual(line, "Codex turn ended without a report again after linkC nudged it; "
            + "the task was started at that point. " + tail)
    }

    func testTheDelegatorLineSaysWhyNoNudgeWasTyped() {
        let line = UnreportedTurnEnd.delegatorLine(
            worker: .codex, task: task(.delivered),
            commits: "No commits on main in /work/app since it started.", reason: .nudgeHeld("the user is at its terminal"))
        XCTAssertEqual(line, "Codex turn ended without a report; linkC did not nudge it because the user is at its terminal; "
            + "the task was delivered at that point. " + tail)
    }

    func testTheDelegatorLineSaysANudgeWasTypedButNotRecorded() {
        let line = UnreportedTurnEnd.delegatorLine(
            worker: .codex, task: task(.started),
            commits: "No commits on main in /work/app since it started.", reason: .nudgeNotRecorded("disk full"))
        XCTAssertEqual(line, "Codex turn ended without a report; linkC nudged it but could not record the nudge (disk full), "
            + "so you are told now; the task was started at that point. " + tail)
    }

    /// A row written before nudges has no such key. `loadUnlocked` throws on a decode error, so the row must
    /// still load, as not nudged.
    func testATaskRowWrittenBeforeNudgesDecodesAsNotNudged() throws {
        let json = """
        {"id":"11111111-2222-3333-4444-555555555555","fromAgent":"claude","toAgent":"codex",
         "prompt":"Legacy","files":[],"state":"started","hop":0,"createdAt":"2000-01-01T00:00:00Z",
         "leaseExpiresAt":"2100-01-01T00:00:00Z","unreportedTurnEndNotified":false}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let row = try decoder.decode(TaskRecord.self, from: Data(json.utf8))
        XCTAssertNil(row.unreportedTurnEndNudgedAt)
        XCTAssertEqual(UnreportedTurnEnd.step(for: row), .nudgeWorker)
    }

    func testTheStoreRecordsTheNudge() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-nudge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxStore(workspaceRoot: dir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Do it", files: [])
        let at = Date(timeIntervalSince1970: 5000)

        try store.markUnreportedTurnEndNudged(taskId: task.id, at: at)

        let saved = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(saved.unreportedTurnEndNudgedAt, at)
        XCTAssertFalse(saved.unreportedTurnEndNotified, "a nudge is not the delegator being told")
        XCTAssertThrowsError(try store.markUnreportedTurnEndNudged(taskId: "missing", at: at))
    }
}
