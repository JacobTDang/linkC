import XCTest
@testable import LinkCKit

/// What an agent's screen says about its prompt: whether text typed now lands in an empty prompt, after a draft,
/// or in something else.
final class ComposerScreenTests: XCTestCase {
    private func read(_ rows: [String], plain: [String]? = nil, _ agent: AgentKind) -> ComposerScreen.Reading {
        ComposerScreen.read(rows, plainRows: { plain ?? rows }, agent: agent)
    }

    // MARK: - Claude Code

    /// A named session's box carries the name in its top border (Claude Code 2.1.354).
    private func named(_ prompt: String, under: [String] = ["  ⏵⏵ auto mode on (shift+tab to cycle)"]) -> [String] {
        ["⏺ done",
         "──────────────────────────────────── release-work ─",
         prompt,
         "───────────────────────────────────────────────────"] + under
    }

    func testANamedClaudeSessionsPromptIsRead() {
        XCTAssertEqual(read(named("❯ "), .claude), .empty)
        XCTAssertEqual(read(named("❯ a half typed draft"), .claude), .draft)
    }

    /// While a message waits in Claude's queue its empty prompt says how to get it back.
    func testTheQueueHintIsNotADraft() {
        XCTAssertEqual(read(named("❯ Press up to edit queued messages"), .claude), .empty)
    }

    /// Claude Code 2.1.354 asks some questions under the prompt box, which stays on screen: Enter answers them.
    func testAQuestionUnderClaudesPromptIsAMenu() {
        let rows = named("❯ ", under: [
            "  ⏵⏵ auto mode on (shift+tab to cycle)",
            "───────────────────────────────────────────────────",
            "  Teach auto mode about your environment?",
            "  ❯ 1. Yes",
            "    2. Not now",
            "  enter to confirm · esc to cancel",
        ])
        XCTAssertEqual(read(rows, .claude), .menu)
    }

    func testClaudesPickerIsAMenuAndShellModeIsNoPrompt() {
        XCTAssertEqual(read(["  Select model", "  ❯ 1. Opus", "    2. Sonnet", "  enter to confirm"], .claude), .menu)
        XCTAssertEqual(read(named("! "), .claude), .noPrompt)
    }

    /// A session whose terminal has drawn nothing says nothing.
    func testABlankScreenIsUnreadable() {
        for agent in AgentKind.peers { XCTAssertEqual(read([], agent), .unreadable, agent.rawValue) }
    }

    // MARK: - Codex

    private func codex(_ prompt: String) -> [String] {
        ["› an earlier prompt", "• done", prompt, "  GPT-5.6-Luna low · ~/work", "  ? for shortcuts"]
    }

    /// The example in an empty Codex prompt is drawn dim, so the plain rows leave it out.
    func testCodexsPromptIsReadFromItsLastPromptRow() {
        XCTAssertEqual(read(codex("› Explain this codebase"), plain: codex("›"), .codex), .empty)
        XCTAssertEqual(read(codex("› fix the flaky test"), .codex), .draft)
        XCTAssertEqual(read(codex("› 1. Yes, proceed (y)"), .codex), .menu)
    }

    func testCodexsCapturedScreensHoldNoDraft() throws {
        for name in ["codex-0.159-turn-finished", "codex-0.159-working-narrow", "codex-0.163-working-limit-warning"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .codex), .empty, name)
        }
    }

    // MARK: - OpenCode and Kilo

    func testOpenCodesAndKilosCapturedScreensHoldNoDraft() throws {
        for name in ["opencode-2.2.5-idle", "opencode-2.2.5-working", "opencode-2.2.5-done", "opencode-2.2.5-working-narrow",
                     "opencode-1.18.19-idle", "opencode-1.18.19-working", "opencode-1.18.19-done"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .opencode), .empty, name)
        }
        for name in ["kilo-idle", "kilo-working"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .kilo), .empty, name)
        }
    }

    func testTextInOpenCodesBoxIsADraft() {
        let rows = ["  ┃  an earlier prompt", "  ┃", "  ┃  fix the flaky test", "  ┃", "  ┃  Build · Big Pickle OpenCode",
                    "  ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀", "  ~/work  tab agents"]
        XCTAssertEqual(read(rows, .opencode), .draft)
        XCTAssertEqual(read(rows, .kilo), .draft)
    }

    // MARK: - DeepSeek, and the rest

    func testDshsPromptRowHoldsWhatIsTyped() {
        XCTAssertEqual(read(["dsh session abc", "dsh> "], .dsh), .empty)
        XCTAssertEqual(read(["dsh session abc", "dsh>"], .dsh), .empty)
        XCTAssertEqual(read(["dsh session abc", "dsh> fix the"], .dsh), .draft)
        XCTAssertEqual(read(["dsh> earlier", "dsh working… (Ctrl-C stops the run)"], .dsh), .empty)
    }

    /// An agent whose prompt linkC cannot read is not taken to hold a draft.
    func testAnUnreadPromptIsUnreadable() throws {
        XCTAssertEqual(read(try CodexScreenFixture.rows("crush-0.101.0-idle"), .crush), .unreadable)
        XCTAssertEqual(read(try CodexScreenFixture.rows("freebuff-0.2.36-working"), .freebuff), .unreadable)
    }

    /// A prompt drawn as Claude's is, a box or rules around a pointer, is read the same way.
    func testABoxedPromptOfAnotherAgentIsRead() {
        XCTAssertEqual(read(["────────────", "> a draft", "────────────"], .agy), .draft)
        XCTAssertEqual(read(["────────────", "> Type your message", "────────────"], plain: ["────────────", ">", "────────────"], .agy), .empty)
    }
}
