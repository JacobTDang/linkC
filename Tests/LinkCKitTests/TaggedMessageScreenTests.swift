import XCTest
@testable import LinkCKit

/// What an agent's terminal shows once linkC has pasted a tagged message into it: a brief with its blocks, and a
/// completion with a `<report>` block. The frames are in `Fixtures/*-composed-*.txt`, read the way the once-a-second
/// sweep reads them. Unlike the captured fixtures, they were composed by hand in the layout of the captured Codex
/// and OpenCode frames, not captured from a live terminal. The first test ties each one to the text linkC composes,
/// so a change to that text is a change to them.
@MainActor
final class TaggedMessageScreenTests: XCTestCase {
    private let codexTaskId = "5EB4C0DE-0000-4000-8000-000000000001"
    private let openCodeTaskId = "9C2D4E6F-0000-4000-8000-000000000042"

    /// The brief the Codex fixture shows. Its context quotes a phrase Codex's own usage banner uses.
    private var codexBrief: String {
        AppCoordinator.deliveryFrame(for: TaskRecord(
            id: codexTaskId, fromAgent: .claude, toAgent: .codex,
            prompt: "Run `sleep 20; echo done` in the shell and reply with the output. Nothing else.",
            context: "The last attempt stopped with \"You've reached your usage limit\" before it printed anything. Run it once more.",
            outputFormat: "Only the command's output."))
    }

    private var openCodeBrief: String {
        AppCoordinator.deliveryFrame(for: TaskRecord(
            id: openCodeTaskId, fromAgent: .claude, toAgent: .opencode,
            prompt: "Write a 200-word story about a lighthouse keeper to story.txt, then run wc -w story.txt.",
            context: "The story is for the lighthouse page of the docs site.", outputFormat: "Only the word count."))
    }

    /// The completion the delegator's fixture shows: the worker's summary quotes a Codex rate-limit error.
    private var completion: String {
        LinkCFrame.completionPrompt(
            taskId: codexTaskId, body: "done (unverified)",
            report: TaskReport(status: "done", summary: "The command printed done. The log shows the first run failed with 429 Too Many Requests before the retry went through."),
            from: .codex)
    }

    private func rows(_ name: String) throws -> [String] { try CodexScreenFixture.rows(name) }

    /// `text` with the whitespace and the input box's drawing characters taken out: a terminal wraps a long line
    /// anywhere, so only the characters in order say what was shown.
    private func compact(_ text: String) -> String {
        text.filter { !$0.isWhitespace && $0 != "›" && $0 != "┃" }
    }

    /// The rows of `name` from its marker row up to the first row a tool or the agent drew after the message.
    private func shownMessage(_ name: String, endingBefore end: (String) -> Bool) throws -> String {
        let all = try rows(name)
        let start = try XCTUnwrap(all.firstIndex { $0.contains("[linkC task") }, "no marker row in \(name)")
        let stop = try XCTUnwrap(all[start...].firstIndex { end($0.trimmingCharacters(in: .whitespaces)) }, "no end of the message in \(name)")
        return compact(all[start..<stop].joined(separator: "\n"))
    }

    func testTheFixturesShowTheTextLinkCComposes() throws {
        let codex = try shownMessage("codex-0.159-composed-working-tagged-brief") { $0.hasPrefix("• ") }
        XCTAssertEqual(codex, compact(codexBrief))
        let finished = try shownMessage("codex-0.159-composed-turn-finished-completion-with-report") { $0.hasPrefix("• ") }
        XCTAssertEqual(finished, compact(completion))
        let openCode = try shownMessage("opencode-2.2.5-composed-working-tagged-brief") { $0.hasPrefix("I'll start") }
        XCTAssertEqual(openCode, compact(openCodeBrief))
    }

    /// A brief with blocks fills the input echo for thirty rows; the status row under it still says a turn runs.
    func testACodexTurnThatBeganWithATaggedBriefReadsAsWorking() throws {
        XCTAssertEqual(TerminalPreview.liveActivity(from: try rows("codex-0.159-composed-working-tagged-brief"), agent: .codex), "Working")
    }

    func testAnOpenCodeTurnThatBeganWithATaggedBriefReadsAsWorking() throws {
        XCTAssertEqual(TerminalPreview.liveActivity(from: try rows("opencode-2.2.5-composed-working-tagged-brief"), agent: .opencode), "Working")
    }

    /// A delegator that has read a completion with a report, and answered it, is done.
    func testACodexTurnThatEndedAfterACompletionWithAReportReadsAsNotWorking() throws {
        XCTAssertNil(TerminalPreview.liveActivity(from: try rows("codex-0.159-composed-turn-finished-completion-with-report"), agent: .codex))
    }

    /// The summary of a report, like a brief's context, may quote what a limit banner says. On the screen the text is
    /// there to be read as a limit, and only what linkC itself typed is set aside, wherever the terminal wrapped it.
    func testAQuotedLimitPhraseIsReadAsALimitOnlyWhenLinkCDidNotTypeIt() throws {
        let brief = try rows("codex-0.159-composed-working-tagged-brief").joined(separator: "\n")
        XCTAssertEqual(LimitDetector.detectLimit(inOutput: brief, agent: .codex)?.matchedPattern, "You've reached your usage limit",
                       "the fixture does show the phrase")
        XCTAssertNil(LimitDetector.detectLimit(inOutput: brief, agent: .codex, ignoringInjected: [codexBrief]))

        let reply = try rows("codex-0.159-composed-turn-finished-completion-with-report").joined(separator: "\n")
        XCTAssertEqual(LimitDetector.detectLimit(inOutput: reply, agent: .codex)?.matchedPattern, "429 Too Many Requests",
                       "wrapped over two rows on the screen")
        XCTAssertNil(LimitDetector.detectLimit(inOutput: reply, agent: .codex, ignoringInjected: [completion]))
    }
}
