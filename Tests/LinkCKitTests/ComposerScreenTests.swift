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

    /// A draft pushes its first row, the one with the pointer, up the screen.
    func testALongCodexDraftIsADraft() {
        let draft = ["› first line"] + (2...25).map { "  line \($0)" }
        XCTAssertEqual(read(["• done"] + draft + ["  GPT-5.6-Luna low · ~/work"], .codex), .draft)
    }

    func testCodexsCapturedScreensHoldNoDraft() throws {
        for name in ["codex-0.159-turn-finished", "codex-0.159-working-narrow", "codex-0.163-working-limit-warning"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .codex), .empty, name)
        }
    }

    // MARK: - OpenCode and Kilo

    func testOpenCodesAndKilosCapturedScreensHoldNoDraft() throws {
        for name in ["opencode-2.2.5-idle", "opencode-2.2.5-working", "opencode-2.2.5-done", "opencode-2.2.5-working-narrow",
                     "opencode-2.2.5-idle-wide", "opencode-2.2.5-working-wide", "opencode-2.2.5-done-wide",
                     "opencode-1.18.19-idle", "opencode-1.18.19-working", "opencode-1.18.19-done"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .opencode), .empty, name)
        }
        for name in ["kilo-idle", "kilo-working", "kilo-rate-limit"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .kilo), .empty, name)
        }
    }

    func testTextInOpenCodesBoxIsADraft() {
        let rows = ["  ┃  an earlier prompt", "  ┃", "  ┃  fix the flaky test", "  ┃", "  ┃  Build · Big Pickle OpenCode",
                    "  ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀", "  ~/work  tab agents"]
        XCTAssertEqual(read(rows, .opencode), .draft)
        XCTAssertEqual(read(rows, .kilo), .draft)
    }

    /// On a wide screen a side column shares the box's rows, its last one included.
    func testTheSideColumnBesideOpenCodesBoxIsNotADraft() {
        let side = "        docs-server connected"
        let box = { (typed: String) in
            ["  ┃", "  ┃  \(typed)".padding(toLength: 24, withPad: " ", startingAt: 0) + side, "  ┃", "  ┃  Build · Big Pickle",
             "  ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀" + side, "  ~/work"]
        }
        XCTAssertEqual(read(box(""), .opencode), .empty)
        XCTAssertEqual(read(box("a draft"), .opencode), .draft)
    }

    func testAnOpenCodeDraftThatEndsWithALineBreakIsADraft() {
        let rows = ["  ┃", "  ┃  fix the flaky test", "  ┃", "  ┃", "  ┃  Build · Big Pickle OpenCode", "  ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀", "  ~/work"]
        XCTAssertEqual(read(rows, .opencode), .draft)
    }

    /// A question stands where the box was: a Return would pick its highlighted answer.
    func testAScreenWithoutOpenCodesBoxHasNoPrompt() throws {
        for name in ["kilo-permission", "kilo-connect"] {
            for agent in [AgentKind.kilo, .opencode] {
                XCTAssertEqual(read(try CodexScreenFixture.rows(name), agent), .noPrompt, "\(name) \(agent.rawValue)")
            }
        }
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

    /// The prompt of these is not read, but a question of theirs is: a Return would answer it.
    func testAQuestionOfAnAgentWhosePromptIsNotReadIsAMenu() throws {
        for name in ["crush-0.101.0-permission", "crush-0.101.0-permission-narrow", "crush-0.101.0-nokey-enter-key"] {
            XCTAssertEqual(read(try CodexScreenFixture.rows(name), .crush), .menu, name)
        }
        XCTAssertEqual(read(try CodexScreenFixture.rows("freebuff-0.2.36-question"), .freebuff), .menu)
        for agent in [AgentKind.agy, .cursor, .grok] {
            XCTAssertEqual(read(["Allow this command?", "❯ 1. Yes", "  2. No"], agent), .menu, agent.rawValue)
            XCTAssertEqual(read(["Two steps:", "1. build", "2. test"], agent), .unreadable, agent.rawValue)
        }
    }

    /// A prompt drawn as Claude's is, a box or rules around a pointer, is read the same way.
    func testABoxedPromptOfAnotherAgentIsRead() {
        XCTAssertEqual(read(["────────────", "> a draft", "────────────"], .agy), .draft)
        XCTAssertEqual(read(["────────────", "> Type your message", "────────────"], plain: ["────────────", ">", "────────────"], .agy), .empty)
    }
}
