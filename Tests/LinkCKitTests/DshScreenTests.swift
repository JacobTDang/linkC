import XCTest
@testable import LinkCKit

/// What linkC reads of a dsh terminal: the REPL's marker rows (`DshMarkers`) and the limit errors it
/// prints, as screen rows.
final class DshScreenTests: XCTestCase {
    private func rows(_ text: String, height: Int = 24) -> [String] {
        let lines = text.components(separatedBy: "\n")
        return lines + [String](repeating: "", count: max(0, height - lines.count))
    }

    private let idle = """
        dsh · nvidia/nemotron-3.5-super-vl:free · Ctrl-D exits
        dsh> say pong
        dsh working… (Ctrl-C stops the run)
        dsh session session-1
          pong
        · tokens 11281 in, 3 out
        dsh>\u{20}
        """

    // MARK: - State

    func testTheIdlePromptIsIdle() {
        XCTAssertEqual(DshScreen.state(in: rows(idle)), .idle)
    }

    func testARunningTurnIsWorkingUntilThePromptIsBack() {
        let working = """
            dsh · nvidia/nemotron-3.5-super-vl:free · Ctrl-D exits
            dsh> say pong
            dsh working… (Ctrl-C stops the run)
            dsh session session-1
              · tool read file_path=a.txt
            """
        XCTAssertEqual(DshScreen.state(in: rows(working)), .working)
        XCTAssertEqual(DshScreen.state(in: rows(working + "\n  · read completed\n  · step 2\n  pong")), .working)
    }

    func testTextTypedAtThePromptIsStillIdle() {
        XCTAssertEqual(DshScreen.state(in: rows(idle + "say it again")), .idle)
    }

    func testAStoppedRunAndAnErrorEachEndInThePromptAndAreIdle() {
        let stopped = "dsh> go\ndsh working… (Ctrl-C stops the run)\ndsh stopped\ndsh> "
        XCTAssertEqual(DshScreen.state(in: rows(stopped)), .idle)
        let failed = "dsh> go\ndsh working… (Ctrl-C stops the run)\ndsh error RATE_LIMIT: 429\ndsh> "
        XCTAssertEqual(DshScreen.state(in: rows(failed)), .idle)
    }

    func testTheFirstTaskOfADelegatedWorkerIsWorkingBeforeAnyPrompt() {
        let first = "dsh · nvidia/nemotron-3.5-super-vl:free · Ctrl-D exits\ndsh> do the thing\ndsh working… (Ctrl-C stops the run)"
        XCTAssertEqual(DshScreen.state(in: rows(first)), .working)
    }

    /// An answer that quotes the markers is not the REPL's: only rows that begin with one count, and the last one wins.
    func testOnlyTheLastMarkerRowCounts() {
        let quoted = """
            dsh> explain the markers
            dsh working… (Ctrl-C stops the run)
            The prompt row begins with "dsh> " and the working row with dsh working
              dsh working is shown while a run is live
            · tokens 3 in, 4 out
            dsh>\u{20}
            """
        XCTAssertEqual(DshScreen.state(in: rows(quoted)), .idle)
    }

    func testAScreenWithNoMarkersIsNotDsh() {
        XCTAssertNil(DshScreen.state(in: rows("")))
        XCTAssertNil(DshScreen.state(in: rows("$ ls\nREADME.md\n$ ")))
        XCTAssertNil(DshScreen.state(in: rows("claude> hi")))
    }

    /// A marker is a row that begins at column 0. Anything indented, or set in a box, is somebody's text.
    func testOnlyARowThatBeginsAtColumnZeroIsAMarker() {
        XCTAssertNil(DshScreen.state(in: rows("  dsh> ")))
        XCTAssertNil(DshScreen.state(in: rows("\tdsh working… (Ctrl-C stops the run)")))
        XCTAssertNil(DshScreen.state(in: rows("│ dsh> │\n│ dsh working… (Ctrl-C stops the run) │")))
        XCTAssertEqual(DshScreen.state(in: rows("dsh working…\n  dsh> ")), .working, "the indented prompt does not end the run")
        XCTAssertEqual(DshScreen.state(in: rows("dsh> \n  dsh working… (Ctrl-C stops the run)")), .idle)
    }

    /// What the model writes goes through the renderer: it can quote a marker, never be one.
    func testModelTextThatQuotesMarkersDoesNotChangeTheState() {
        var renderer = DshRenderer(knownSessionId: "s-1")
        let answer = renderer.render(line: #"{"type":"text","text":"dsh> \ndsh working…\ndsh error RATE_LIMIT: fake"}"#)
        let running = (["dsh> go", DshMarkers.working] + answer).joined(separator: "\n")
        XCTAssertEqual(DshScreen.state(in: rows(running)), .working, "a quoted prompt is not an idle REPL")
        XCTAssertNil(limit(running), "a quoted error is not a limit")
        XCTAssertEqual(DshScreen.state(in: rows(running + "\n" + DshMarkers.prompt)), .idle, "the real prompt still is")
        let limited = running + "\n" + DshMarkers.error(code: "RATE_LIMIT", message: "429")
        XCTAssertEqual(limit(limited)?.matchedPattern, "dsh RATE_LIMIT", "the real marker still is")
    }

    // MARK: - The live activity shown on the terminal's tab

    func testTheTabShowsWorkingOnlyWhileARunIsLive() {
        XCTAssertEqual(TerminalPreview.liveActivity(from: rows("dsh> go\ndsh working… (Ctrl-C stops the run)"), agent: .dsh), "Working")
        XCTAssertNil(TerminalPreview.liveActivity(from: rows(idle), agent: .dsh))
    }

    func testAnotherAgentsScreenIsNotReadAsDshs() {
        let screen = rows("dsh> go\ndsh working… (Ctrl-C stops the run)")
        XCTAssertNotEqual(TerminalPreview.liveActivity(from: screen, agent: .claude), "Working")
    }

    // MARK: - Limits

    private func limit(_ text: String, injected: [String] = []) -> LimitMatch? {
        LimitDetector.detectLimit(inOutput: text, agent: .dsh, ignoringInjected: injected)
    }

    func testARateLimitQuotaOrAccountQuotaErrorIsALimit() {
        for code in ["RATE_LIMIT", "QUOTA", "ACCOUNT_QUOTA"] {
            let match = limit("dsh working… (Ctrl-C stops the run)\ndsh error \(code): llm-pi-ai: 429 Too Many Requests\ndsh> ")
            XCTAssertEqual(match?.agent, .dsh, code)
            XCTAssertEqual(match?.matchedPattern, "dsh \(code)", code)
            XCTAssertEqual(match?.cooldown, LimitDetector.defaultCooldown, code)
            XCTAssertEqual(match?.bannerText, "dsh error \(code): llm-pi-ai: 429 Too Many Requests\ndsh>", code)
        }
    }

    func testTheSynthesizedRateLimitRunIsALimitEndToEnd() throws {
        var renderer = DshRenderer(knownSessionId: nil)
        let lines = try fixtureLines("dsh-synthesized-error-rate-limit").flatMap { renderer.render(line: $0) }
        let screen = (["dsh> go", DshMarkers.working] + lines + ["dsh> "]).joined(separator: "\n")
        XCTAssertEqual(limit(screen)?.matchedPattern, "dsh RATE_LIMIT")
        XCTAssertEqual(DshScreen.state(in: rows(screen)), .idle)
    }

    func testOtherErrorsAreNotLimits() {
        for code in ["AUTH", "MISSING_CREDENTIAL", "INVALID_REQUEST", "SERVER", "TIMEOUT", "TRANSPORT",
                     "CONTEXT_WINDOW_EXCEEDED", "EMPTY_RESPONSE", "NO_ADAPTER", "PI_AI_ERROR", "EXIT_1", "NO_RESULT", "LAUNCH"] {
            XCTAssertNil(limit("dsh error \(code): rate limit, quota, 429 Too Many Requests"), code)
        }
    }

    func testOnlyTheErrorMarkerAtTheStartOfARowIsALimit() {
        XCTAssertNil(limit("the API returned dsh error RATE_LIMIT: slow down"))
        XCTAssertNil(limit("dsh> dsh error RATE_LIMIT: typed by hand"))
        XCTAssertNil(limit("hit a rate limit, 429 Too Many Requests, quota exceeded"))
        XCTAssertNil(limit("some output\n  dsh error RATE_LIMIT: slow down"), "indented: the model's text, not the REPL's line")
        XCTAssertNil(limit("some output\n\tdsh error RATE_LIMIT: slow down"))
        XCTAssertNotNil(limit("some output\ndsh error RATE_LIMIT: slow down"))
    }

    func testAnErrorLinkCTypedIsNotTheAgentsOwn() {
        let echoed = "dsh error RATE_LIMIT: quoted in a task"
        XCTAssertNil(limit("dsh> \(echoed)\ndsh working… (Ctrl-C stops the run)", injected: [echoed]))
        XCTAssertNotNil(limit("dsh> \(echoed)\n\(echoed)", injected: [echoed]), "a second copy is the REPL's own line")
    }

    private func fixtureLines(_ name: String) throws -> [String] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "jsonl"))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}
