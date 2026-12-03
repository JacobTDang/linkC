import XCTest
@testable import LinkCKit

/// The one-line preview of a composed prompt that people read (the inbox listing, the dashboard): linkC's tag
/// lines and the rules it adds are left out, so what is left is who it is from and what they wrote.
final class PromptPreviewTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private var inbox: InboxStore { InboxStore(workspaceRoot: tempDir.path) }

    // MARK: - The helper

    func testAPeerNotePreviewsAsItsMarkerAndItsMessage() throws {
        let note = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "The build is green.\nShip it.")
        XCTAssertEqual(LinkCFrame.preview(note.prompt), "[Peer Note from Codex] The build is green. Ship it.")
    }

    func testTheContextAndTheInstructionsAreLeftOutAndTheOutputFormatStays() throws {
        let note = try inbox.enqueue(
            from: .codex, to: .claude, kind: .peerNote, body: "Review the layout PR.", fromProject: "/x/app", fromSessionId: "s",
            context: "PR 12 changes Layout.swift.\nThe grid math is the risky part.", outputFormat: "Approve or request changes.")
        XCTAssertTrue(note.prompt.contains("<instructions>"), note.prompt)
        XCTAssertEqual(LinkCFrame.preview(note.prompt), "[Peer Note from Codex · app] Review the layout PR. Approve or request changes.")
    }

    func testACompletionPreviewsAsItsOutcomeAndTheWorkersSummary() throws {
        let completion = try inbox.enqueue(
            from: .codex, to: .claude, kind: .completion, taskId: "ab12cd34-0000", body: "done (unverified)",
            report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite: 12 passed."))
        XCTAssertEqual(LinkCFrame.preview(completion.prompt), "[linkC task ab12cd34] done (unverified) Fixed the parser. Ran the suite: 12 passed.")
    }

    func testACompletionWithNoReportIsItsOneLine() throws {
        let completion = try inbox.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "ab12cd34-0000", body: "expired — lease lapsed")
        XCTAssertEqual(LinkCFrame.preview(completion.prompt), "[linkC task ab12cd34] expired — lease lapsed")
    }

    @MainActor
    func testATaskBriefPreviewsAsItsMarkerItsTaskAndTheOutputFormat() {
        let task = TaskRecord(id: "abcdef12-3456", fromAgent: .claude, toAgent: .codex, prompt: "Fix the failing parser test.",
                              context: "Parser.swift:40 drops the last token.", outputFormat: "Name the root cause first.")
        XCTAssertEqual(
            LinkCFrame.preview(AppCoordinator.deliveryFrame(for: task)),
            "[linkC task abcdef12 from Claude Code] Fix the failing parser test. Name the root cause first. "
                + "Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), "
                + "and anything left undone; say plainly if a check was skipped. At most 1,000 characters.")
    }

    func testWhitespaceCollapsesToSingleSpaces() {
        XCTAssertEqual(LinkCFrame.preview("  [Peer Note from Codex]\n\n<message>\n\tone   two\r\n three\n</message>\n"),
                       "[Peer Note from Codex] one two three")
    }

    func testTextWithNoBlocksIsOnlyCollapsed() {
        XCTAssertEqual(LinkCFrame.preview("Plain  text\nacross lines"), "Plain text across lines")
        XCTAssertEqual(LinkCFrame.preview(""), "")
    }

    /// Only a line that is nothing but a block's tag is a tag line: the sender's own text that mentions one, or an
    /// unknown tag, is theirs.
    func testATagMentionedInTheMiddleOfALineOrAnUnknownTagIsKept() {
        XCTAssertEqual(LinkCFrame.preview("<message>\nWrap it in <context> tags.\n<note>\nx\n</message>"),
                       "Wrap it in <context> tags. <note> x")
    }

    func testAContextBlockEndsAtItsOwnClosingTag() {
        XCTAssertEqual(LinkCFrame.preview("<context>\nBackground.\n</instructions>\nstill background\n</context>\n\n<task>\nDo it.\n</task>"),
                       "Do it.")
    }

    // MARK: - Where it is used

    func testTheInboxListingPreviewsAMessageOnOneLineAtEachLength() throws {
        _ = try inbox.enqueue(
            from: .codex, to: .claude, kind: .peerNote, body: "Review the layout PR.", context: "PR 12 changes Layout.swift.",
            outputFormat: "Approve or request changes.")
        let delivered = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "Hi.\nSecond line that goes on for a while longer.",
                                          outputFormat: "Short.")
        try inbox.markMessageDelivered(id: delivered.id)

        let server = MCPServer(workspaceRoot: tempDir.path, environment: ["LINKC_AGENT": "claude"], ancestorResolver: { _ in nil },
                               modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:], kiloModels: { _ in [] },
                               modelLists: TestModelLists.none)
        let text = try mcpCall(server, "linkc_get_inbox").text

        XCTAssertTrue(text.contains("- **Content:** [Peer Note from Codex] Review the layout PR. Approve or request changes.\n\n"), text)
        XCTAssertTrue(text.contains("- [delivered] Codex → Claude Code: [Peer Note from Codex] Hi. Second line t...\n"), text)
    }

    func testTheDashboardShowsACompletionAndAPeerNoteAsOneLine() throws {
        _ = try inbox.enqueue(from: .cursor, to: .claude, kind: .completion, taskId: "ab12cd34-0000", body: "done (unverified)",
                              report: TaskReport(status: "done", summary: "Fixed the parser.\nRan the suite: 12 passed."))
        _ = try inbox.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "Review the layout PR.", context: "PR 12.",
                              outputFormat: "Approve or request changes.")

        let data = AgentDashboardAggregator().aggregateProject(workspacePath: tempDir.path, liveSessions: [])

        XCTAssertEqual(data.activityItems.first { $0.kind == .completedTask }?.body,
                       "done (unverified) Fixed the parser. Ran the suite: 12 passed.")
        XCTAssertEqual(data.activityItems.first { $0.kind == .delegatedTask }?.body,
                       "[Peer Note from Codex] Review the layout PR. Approve or request changes.")
    }
}
