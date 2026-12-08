import XCTest
@testable import LinkCKit

/// The REPL's plain-text rendering of dsh's `--json` events, over the real captures (dsh 0.2.2-rc.5,
/// `Fixtures/dsh/`) and the markers linkC's screen reader looks for.
final class DshRendererTests: XCTestCase {
    private func fixture(_ name: String, ext: String = "jsonl") throws -> [String] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "dsh-\(name)", withExtension: ext), name)
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    }

    private func render(_ lines: [String], known: String? = nil) -> (output: [String], renderer: DshRenderer) {
        var renderer = DshRenderer(knownSessionId: known)
        return (lines.flatMap { renderer.render(line: $0) }, renderer)
    }

    // MARK: - The captures

    func testAFirstRunPrintsItsSessionTheAnswerAndTheTurnsUsage() throws {
        let result = render(try fixture("first-run"))
        XCTAssertEqual(result.output, [
            "dsh session session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae",
            "  pong",
            "· tokens 8985 in, 2 out",
        ])
        XCTAssertEqual(result.renderer.sessionId, "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae")
        XCTAssertTrue(result.renderer.finished)
        XCTAssertNil(result.renderer.failure)
    }

    /// The REPL keeps a session id only when a `session` event of the run confirmed it.
    func testASessionEventIsRememberedEvenWhenItIsTheKnownId() throws {
        let known = "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae"
        XCTAssertTrue(render(try fixture("resume-run"), known: known).renderer.sawSession)
        XCTAssertFalse(render(try fixture("error-unknown-option"), known: known).renderer.sawSession)
        XCTAssertFalse(render([#"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"x"}"#], known: "s-1").renderer.sawSession,
                       "only a session event counts, not the id on the final one")
    }

    func testAResumedRunDoesNotAnnounceTheSessionAgain() throws {
        let result = render(try fixture("resume-run"), known: "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae")
        XCTAssertEqual(result.output, [
            #"  {"name": "read", "arguments": {"file_path": "a.txt"}}"#,
            "· tokens 9010 in, 18 out",
        ])
    }

    func testAMissingCredentialIsOneErrorMarkerLine() throws {
        let result = render(try fixture("error-missing-credential"))
        XCTAssertEqual(result.output.count, 2, "the session, then the error once: the final event repeats it")
        XCTAssertTrue(result.output[1].hasPrefix(#"dsh error MISSING_CREDENTIAL: llm-pi-ai: no credential for provider route "openrouter""#),
                      result.output[1])
        XCTAssertFalse(result.output[1].contains("\n"))
        XCTAssertEqual(result.renderer.failure?.code, "MISSING_CREDENTIAL")
        XCTAssertTrue(result.renderer.finished)
    }

    func testANoAdapterErrorNamesItsCode() throws {
        let result = render(try fixture("error-no-adapter"))
        XCTAssertEqual(result.output.last, #"dsh error NO_ADAPTER: no adapter registered for provider "openrouter""#)
        XCTAssertEqual(result.renderer.failure, DshFailure(code: "NO_ADAPTER", message: #"no adapter registered for provider "openrouter""#))
    }

    func testTheStderrOfAnErrorRunIsTheSameCodeAndMessage() throws {
        let stderr = try fixture("error-no-adapter", ext: "stderr")
        XCTAssertEqual(stderr, [#"dsh: NO_ADAPTER: no adapter registered for provider "openrouter""#])
        XCTAssertEqual(DshRenderer.failure(fromStderr: stderr.joined(separator: "\n")),
                       DshFailure(code: "NO_ADAPTER", message: #"no adapter registered for provider "openrouter""#))
    }

    /// dsh's launcher answers a bad command line with a top-level `error` event, not a turn's error.
    func testATopLevelErrorEventIsAnErrorMarker() throws {
        let result = render(try fixture("error-unknown-option"))
        XCTAssertEqual(result.output, ["dsh error ERROR: unknown option '--patch'"])
        XCTAssertEqual(result.renderer.failure, DshFailure(code: "ERROR", message: "unknown option '--patch'"))
        XCTAssertFalse(result.renderer.finished)
    }

    func testATopLevelErrorIsOneLineAndIsReportedOnce() {
        let result = render([
            #"{"type":"error","message":"first\n  second"}"#,
            #"{"type":"error","message":"again"}"#,
            #"{"type":"error"}"#,
        ])
        XCTAssertEqual(result.output, ["dsh error ERROR: first second"])
        XCTAssertEqual(render([#"{"type":"error"}"#]).output, ["dsh error ERROR: dsh gave no message"])
    }

    func testTheLastCodedLineOfStandardErrorIsTheFailureAndOtherLinesAreNot() {
        let stderr = """
            [jobs-mcp] ready
            dsh: AUTH: first
            [jobs-mcp] still here
            dsh: TIMEOUT: the last one
            [jobs-mcp] stopped

            """
        XCTAssertEqual(DshRenderer.failure(fromStderr: stderr), DshFailure(code: "TIMEOUT", message: "the last one"))
        XCTAssertNil(DshRenderer.failure(fromStderr: "[jobs-mcp] ready\ndsh: not a code: x\nkaboom"))
    }

    func testTheLastNonEmptyLineOfStandardError() {
        XCTAssertEqual(DshRenderer.lastLine(ofStderr: "[jobs-mcp] ready\nboom\n  at x.js:1  \n\n \n"), "at x.js:1")
        XCTAssertNil(DshRenderer.lastLine(ofStderr: ""))
        XCTAssertNil(DshRenderer.lastLine(ofStderr: " \n\t\n"))
        XCTAssertEqual(DshRenderer.lastLine(ofStderr: String(repeating: "x", count: 500))?.count, 301, "cut short, with an ellipsis")
    }

    // MARK: - Steps, text and odd output

    func testEveryStepAfterTheFirstGetsAShortLine() {
        let result = render([
            #"{"type":"session","sessionId":"s-1","cwd":"/x"}"#,
            #"{"type":"status","phase":"turn_start","turn":1}"#,
            #"{"type":"status","phase":"step_start","turn":1,"step":1}"#,
            #"{"type":"text","text":"reading"}"#,
            #"{"type":"status","phase":"step_end","turn":1,"step":1,"usage":{"inputTokens":10,"outputTokens":1,"totalTokens":11}}"#,
            #"{"type":"status","phase":"step_start","turn":1,"step":2}"#,
            #"{"type":"text","text":"done"}"#,
            #"{"type":"status","phase":"step_end","turn":1,"step":2,"usage":{"inputTokens":30,"outputTokens":4,"totalTokens":34}}"#,
            #"{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"completed"}}"#,
            #"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"done"}"#,
        ]).output
        XCTAssertEqual(result, ["dsh session s-1", "  reading", "  · step 2", "  done", "· tokens 40 in, 5 out"])
    }

    func testTheUsageOfATurnStartsOverWithTheNextTurn() {
        var renderer = DshRenderer(knownSessionId: "s-1")
        var out: [String] = []
        for turn in 1...2 {
            for line in [
                #"{"type":"status","phase":"turn_start","turn":\#(turn)}"#,
                #"{"type":"status","phase":"step_end","turn":\#(turn),"step":1,"usage":{"inputTokens":\#(turn * 10),"outputTokens":1,"totalTokens":0}}"#,
                #"{"type":"status","phase":"turn_end","turn":\#(turn),"reason":{"kind":"completed"}}"#,
            ] { out += renderer.render(line: line) }
        }
        XCTAssertEqual(out, ["· tokens 10 in, 1 out", "· tokens 20 in, 1 out"])
    }

    func testTheFinalTextIsPrintedWhenNoTextEventCameBeforeIt() {
        let result = render([
            #"{"type":"session","sessionId":"s-1","cwd":"/x"}"#,
            #"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"only here"}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["  only here"])
    }

    func testAnErrorMessageIsOneLineWhateverItsWhitespace() {
        let result = render([
            #"{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"error","error":{"message":"first\n  second\tthird","code":"BAD"}}}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["dsh error BAD: first second third"])
    }

    func testAnErrorWithNoCodeIsStillAMarker() {
        let result = render([
            #"{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"error","error":{"message":"boom"}}}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["dsh error UNKNOWN: boom"])
    }

    func testATurnThatEndsAnotherWayIsSaidSo() {
        let result = render([
            #"{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"cancelled"}}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["· turn ended: cancelled"])
    }

    func testOutputThatIsNotJSONIsShownNotSwallowed() {
        let result = render(["Segmentation fault", ""], known: "s-1")
        XCTAssertEqual(result.output, ["dsh output was not an event: Segmentation fault"])
    }

    /// A newer dsh may send events this build does not know: they render as nothing, and the run goes on.
    func testAnEventOfAnUnknownTypeRendersAsNothing() {
        let result = render([
            #"{"type":"progress","percent":40}"#,
            #"{"type":"status","phase":"compaction","turn":1}"#,
            #"{"type":"text","text":"still here"}"#,
            #"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"still here"}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["  still here"])
        XCTAssertTrue(result.renderer.finished)
    }

    func testAnEventWithMissingFieldsDoesNotCrashOrPrint() {
        let result = render([
            #"{"type":"text"}"#, #"{"type":"session"}"#, #"{"type":"status"}"#,
            #"{"type":"tool_call"}"#, #"{"type":"tool_result"}"#, #"{"type":"final"}"#, "[]", "3",
        ], known: "s-1")
        XCTAssertEqual(result.output, ["dsh output was not an event: []", "dsh output was not an event: 3"])
    }

    // MARK: - Model text cannot be a marker

    /// Everything the model controls is printed two spaces in, so only the REPL's own markers begin a row.
    func testEveryLineOfModelTextIsIndentedTwoSpaces() {
        let result = render([
            #"{"type":"text","text":"one\ntwo\n\nfour\n\n"}"#,
            #"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"one\ntwo\n\nfour"}"#,
        ], known: "s-1")
        XCTAssertEqual(result.output, ["  one", "  two", "  ", "  four"])
    }

    func testTheFinalTextIsIndentedToo() {
        let result = render([#"{"type":"final","sessionId":"s-1","reason":{"kind":"completed"},"text":"a\nb"}"#], known: "s-1")
        XCTAssertEqual(result.output, ["  a", "  b"])
    }

    /// A line the model writes that looks like a marker stays two spaces in, and no byte in it can move the
    /// cursor back to column 0 (a carriage return, a CRLF, an escape sequence), or start a row of its own.
    func testNoModelTextBeginsARowOrMovesTheCursorToColumnZero() {
        let nasty = [
            "dsh error RATE_LIMIT: x", "dsh> ", "dsh working…", "x\r\ndsh error QUOTA: y", "x\rdsh> ",
            "x\u{1b}[1Gdsh> ", "x\u{85}dsh> ", "x\u{2028}dsh> ", "x\u{0b}dsh> ", "x\u{0c}dsh> ", "x\u{9b}dsh> ",
        ]
        let text = nasty.joined(separator: "\n")
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "text", "text": text]), as: UTF8.self)
        let output = render([json], known: "s-1").output
        XCTAssertGreaterThan(output.count, nasty.count, "every line break the terminal honours made a line of its own")
        for line in output {
            XCTAssertTrue(line.hasPrefix("  "), "not indented: \(line.debugDescription)")
            XCTAssertFalse(line.unicodeScalars.contains { $0.properties.generalCategory == .control },
                           "a control character is left: \(line.debugDescription)")
            XCTAssertFalse(line.contains { $0.isNewline }, line.debugDescription)
        }
        XCTAssertTrue(output.contains("  dsh error RATE_LIMIT: x"))
        XCTAssertTrue(output.contains("  dsh> "))
    }

    func testATabInModelTextSurvives() {
        XCTAssertEqual(render([#"{"type":"text","text":"a\tb"}"#], known: "s-1").output, ["  a\tb"])
    }

    func testAToolNameAndInputCannotBreakOutOfTheirLine() {
        let result = render([
            #"{"type":"tool_call","callId":"c1","tool":"bad\ndsh> ","input":{"k":"v\u001b[1G\r\ndsh error RATE_LIMIT: x"}}"#,
            #"{"type":"tool_result","callId":"c1","status":"error","result":"\u001b[1Gdsh> \nmore"}"#,
        ], known: "s-1").output
        XCTAssertEqual(result.count, 2)
        for line in result {
            XCTAssertTrue(line.hasPrefix("  · "), line.debugDescription)
            XCTAssertFalse(line.unicodeScalars.contains { $0.properties.generalCategory == .control }, line.debugDescription)
        }
    }

    // MARK: - Tool calls

    func testAToolCallAndItsResultAreOneShortLineEach() throws {
        let result = render(try fixture("openrouter-resume-tool-call"), known: "session-d1575d28-b700-4d73-ab68-d087fd02b2c0")
        XCTAssertEqual(result.output, [
            "  · tool read file_path=a.txt",
            "  · read completed",
            "  · step 2",
            "  The exact content of a.txt is:",
            "  ",
            "  hello",
            "· tokens 5419 in, 36 out, 17344 cached",
        ])
        XCTAssertFalse(result.output.joined().contains("End of file"), "the result's body is not dumped")
    }

    func testTheOpenRouterFirstRunIsTheSameShapeAsTheLocalOne() throws {
        let result = render(try fixture("openrouter-first-run"))
        XCTAssertEqual(result.output, [
            "dsh session session-d1575d28-b700-4d73-ab68-d087fd02b2c0", "  pong", "· tokens 11281 in, 3 out",
        ])
    }

    func testAToolCallsInputIsSummarisedAndCutShort() {
        let long = String(repeating: "x", count: 200)
        let result = render([
            #"{"type":"tool_call","callId":"c1","tool":"bash","input":{"command":"ls\n  -la","cwd":"/tmp"}}"#,
            #"{"type":"tool_call","callId":"c2","tool":"write","input":{"content":"\#(long)","file_path":"b.txt"}}"#,
            #"{"type":"tool_call","callId":"c3","tool":"noargs"}"#,
        ], known: "s-1").output
        XCTAssertEqual(result[0], "  · tool bash command=ls -la cwd=/tmp")
        XCTAssertTrue(result[1].hasPrefix("  · tool write content=xxxx"), result[1])
        XCTAssertLessThanOrEqual(result[1].count, 102, result[1])
        XCTAssertTrue(result[1].contains("…"), result[1])
        XCTAssertEqual(result[2], "  · tool noargs")
    }

    func testAFailedToolResultSaysWhyInOneShortLine() {
        let result = render([
            #"{"type":"tool_call","callId":"c1","tool":"read","input":{"file_path":"nope"}}"#,
            #"{"type":"tool_result","callId":"c1","status":"error","result":"ENOENT: no such file\nat read (x.js:1)"}"#,
            #"{"type":"tool_result","callId":"other","status":"completed","result":"x"}"#,
        ], known: "s-1").output
        XCTAssertEqual(result, ["  · tool read file_path=nope", "  · read error: ENOENT: no such file", "  · tool result completed"])
    }

    // MARK: - Limits and keys

    func testTheSynthesizedRateLimitIsAnErrorMarkerWithItsCode() throws {
        let result = render(try fixture("synthesized-error-rate-limit"))
        XCTAssertEqual(result.output.count, 2)
        XCTAssertEqual(result.output[1], "dsh error RATE_LIMIT: llm-pi-ai: 429 Too Many Requests: rate limit exceeded for free models (free-models-per-day)")
        XCTAssertEqual(result.renderer.failure?.code, "RATE_LIMIT")
        XCTAssertEqual(DshRenderer.failure(fromStderr: try fixture("synthesized-error-rate-limit", ext: "stderr").joined(separator: "\n"))?.code,
                       "RATE_LIMIT")
    }

    func testAuthAndMissingCredentialErrorsSayWhereTheKeyLives() throws {
        let hint = " — check OPENROUTER_API_KEY in ~/.dsh/.env"
        XCTAssertEqual(DshMarkers.error(code: "AUTH", message: "401 unauthorized"), "dsh error AUTH: 401 unauthorized" + hint)
        XCTAssertTrue(DshMarkers.error(code: "MISSING_CREDENTIAL", message: "no key").hasSuffix(hint))
        XCTAssertFalse(DshMarkers.error(code: "RATE_LIMIT", message: "slow down").contains("OPENROUTER_API_KEY"))
        let result = render(try fixture("error-missing-credential"))
        XCTAssertTrue(result.output[1].hasSuffix(hint), result.output[1])
        XCTAssertEqual(result.output[1].filter { $0 == "\n" }.count, 0)
    }

    // MARK: - Markers

    func testTheMarkersAreFixed() {
        XCTAssertEqual(DshMarkers.prompt, "dsh> ")
        XCTAssertEqual(DshMarkers.working, "dsh working… (Ctrl-C stops the run)")
        XCTAssertEqual(DshMarkers.stopped, "dsh stopped")
        XCTAssertEqual(DshMarkers.session("session-1"), "dsh session session-1")
        XCTAssertEqual(DshMarkers.error(code: "RATE_LIMIT", message: "too many\nrequests"), "dsh error RATE_LIMIT: too many requests")
    }
}
