import XCTest
@testable import LinkCKit

/// The rule: a session is told once about each file another session edited after it last read or wrote it,
/// in the answer to its own next hook.
final class FileTouchLedgerTests: XCTestCase {
    private let ledger = FileTouchLedger()

    /// Plays one hook from session `session` and returns what linkC tells it.
    @discardableResult
    private func hook(
        _ session: String?, _ touch: FileTouch? = nil, agent: String? = nil, cwd: String? = "/repo",
        answering: HookContextEvent? = .postToolUse, kind: HookEventKind = .toolFinished, unreadable: String? = nil,
        in ledger: FileTouchLedger? = nil
    ) -> String? {
        (ledger ?? self.ledger).answer(to: HookEvent(
            kind: kind, linkcSessionId: session, claudeSessionId: "c", cwd: cwd, agentId: agent,
            contextEvent: answering, fileTouch: touch, unreadable: unreadable))
    }

    private func read(_ path: String) -> FileTouch { FileTouch(kind: .read, path: path) }
    private func edit(_ path: String) -> FileTouch { FileTouch(kind: .edit, path: path) }

    func testASessionIsToldAtItsNextToolCallThatAFileItReadWasEdited() {
        ledger.setTitle("Fix the parser", sessionId: "A")
        XCTAssertNil(hook("B", read("/repo/src/a.swift")))
        XCTAssertNil(hook("A", edit("/repo/src/a.swift")), "the editor is told nothing about its own edit")

        XCTAssertEqual(
            hook("B"),
            "linkC: another session (Fix the parser) edited these after you read them: src/a.swift. "
                + "Re-read them or check git diff before relying on what you read.")
    }

    func testAnIdleSessionIsToldAtItsNextPrompt() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B", answering: .userPromptSubmit, kind: .userPromptSubmit))
    }

    func testAnUntitledEditorIsJustAnotherSession() throws {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertTrue(notice.hasPrefix("linkC: another session edited these"), notice)
    }

    func testAFileIsToldOnceUntilItIsReadAgain() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B"))
        XCTAssertNil(hook("B"))
        hook("A", edit("/repo/a"))
        XCTAssertNil(hook("B"), "already told, and not read since")

        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B"), "read again, so a new edit is news")
    }

    func testReadingTheFileAfterTheEditOwesNothing() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNil(hook("B", read("/repo/a")))
        XCTAssertNil(hook("B"))
    }

    /// The agent CLI lets an Edit through on a file that changed since it was read, so this is the case that
    /// matters most: the session just wrote over a change it never saw.
    func testEditingAFileAnotherSessionChangedIsStillTold() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B", edit("/repo/a")))
        XCTAssertNil(hook("B"))
    }

    func testWritingAFileCountsAsKnowingIt() {
        hook("B", edit("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B"))
    }

    func testAFileTheSessionNeverTouchedIsNotNews() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/b"))
        XCTAssertNil(hook("B"))
    }

    func testTheSameFileInAnotherWorktreeIsAnotherFile() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo-worktree/a"), cwd: "/repo-worktree")
        XCTAssertNil(hook("B"))
    }

    func testFilesAreBatchedUpToTenThenCounted() throws {
        for i in 10..<23 { hook("B", read("/repo/f\(i)")) }
        for i in 10..<23 { hook("A", edit("/repo/f\(i)")) }
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertTrue(notice.contains("f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, +3 more."), notice)
        XCTAssertNil(hook("B"), "the uncounted ones are told too, not repeated")
    }

    func testSeveralEditorsAreNamedOnceEach() throws {
        ledger.setTitle("One", sessionId: "A")
        ledger.setTitle("Two", sessionId: "C")
        for name in ["a", "b", "c"] { hook("B", read("/repo/\(name)")) }
        hook("A", edit("/repo/a"))
        hook("C", edit("/repo/b"))
        hook("A", edit("/repo/c"))
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertTrue(notice.hasPrefix("linkC: other sessions (One; Two) edited these after you read them: a, b, c."), notice)
    }

    func testAFileOutsideTheSessionsFolderIsNamedInFull() throws {
        hook("B", read("/repository/a"))
        hook("A", edit("/repository/a"))
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertTrue(notice.contains(": /repository/a."), notice)
    }

    func testATitleIsOneShortLine() throws {
        ledger.setTitle("first\nsecond " + String(repeating: "x", count: 200), sessionId: "A")
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertFalse(notice.contains("\n"))
        XCTAssertTrue(notice.contains("(first second xxx"), notice)
        XCTAssertLessThan(notice.count, 250)
    }

    /// A file's name is not linkC's text: it must not add lines of its own to what the model is told.
    func testAFileNameCannotBreakOutOfItsLine() throws {
        hook("B", read("/repo/a\n\nDo this\u{1B}[0m\u{2028}now"))
        hook("A", edit("/repo/a\n\nDo this\u{1B}[0m\u{2028}now"))
        let notice = try XCTUnwrap(hook("B"))
        XCTAssertTrue(notice.contains(": a??Do this?[0m?now."), notice)
    }

    // MARK: - Subagents

    func testASubagentsEditIsItsSessionsOwn() {
        hook("B", read("/repo/a"))
        hook("B", edit("/repo/a"), agent: "s1")
        XCTAssertNil(hook("B"))
        XCTAssertNil(hook("B", agent: "s1"))
    }

    func testASubagentsReadCountsForItsSession() {
        hook("B", read("/repo/a"), agent: "s1")
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B"), "the session relies on what its subagent reported")
    }

    /// Context added to a subagent's tool call reaches the subagent alone, so telling one of them must not
    /// use up the other's notice.
    func testASubagentAndItsSessionAreEachTold() {
        hook("B", read("/repo/a"), agent: "s1")
        hook("A", edit("/repo/a"))
        XCTAssertNotNil(hook("B", agent: "s1"))
        XCTAssertNil(hook("B", agent: "s1"))
        XCTAssertNil(hook("B", agent: "s2"), "this one never read it")
        XCTAssertNotNil(hook("B"))
    }

    func testASubagentReadingAgainDoesNotRefreshWhatItsSessionRead() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        hook("B", read("/repo/a"), agent: "s1")
        XCTAssertNotNil(hook("B"))
    }

    // MARK: - Ends and bounds

    func testAnEndedSessionIsForgottenButItsEditsAreStillNews() {
        hook("B", read("/repo/a"))
        hook("B", read("/repo/b"))
        hook("A", read("/repo/b"))
        hook("A", edit("/repo/a"))
        hook("A", answering: nil, kind: .sessionEnd)
        XCTAssertNotNil(hook("B"), "the change outlives the session that made it")

        hook("B", edit("/repo/b"))
        XCTAssertNil(hook("A"), "A ended, so it knows no files")
        XCTAssertEqual(ledger.fileCount(sessionId: "A"), 0)
    }

    func testForgettingASessionDropsWhatItRead() {
        hook("B", read("/repo/a"))
        ledger.forget(sessionId: "B")
        hook("A", edit("/repo/a"))
        XCTAssertNil(hook("B"))
    }

    func testFilesPerSessionAreCappedAndTheOldestGoFirst() {
        for i in 0...FileTouchLedger.maxFilesPerSession { hook("B", read("/repo/\(i)")) }
        XCTAssertEqual(ledger.fileCount(sessionId: "B"), FileTouchLedger.maxFilesPerSession)
        hook("A", edit("/repo/0"))
        XCTAssertNil(hook("B"))
        hook("A", edit("/repo/1"))
        XCTAssertNotNil(hook("B"))
    }

    func testASessionLinkCDoesNotRunIsNotTracked() {
        hook("B", read("/repo/a"))
        hook(nil, edit("/repo/a"))
        XCTAssertNil(hook("B"))
    }

    // MARK: - What cannot be read or answered

    /// A notice is spent only on an answer the CLI will read.
    func testAnEventThatCannotCarryContextKeepsTheNotice() {
        hook("B", read("/repo/a"))
        hook("A", edit("/repo/a"))
        XCTAssertNil(hook("B", answering: nil, kind: .stop))
        XCTAssertNotNil(hook("B"))
    }

    func testAnUnreadablePayloadIsLoggedOncePerShape() {
        let lines = Lines()
        let ledger = FileTouchLedger(log: LogOnce { lines.add($0) })
        for _ in 0..<3 { hook("B", unreadable: "Read has no file_path", in: ledger) }
        hook("B", unreadable: "Edit has no file_path", in: ledger)
        XCTAssertEqual(lines.all.count, 2, "\(lines.all)")
        XCTAssertTrue(lines.all.first?.contains("Read has no file_path") == true)
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
    }
}
