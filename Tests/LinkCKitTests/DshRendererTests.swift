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
            "pong",
            "· tokens 8985 in, 2 out",
        ])
        XCTAssertEqual(result.renderer.sessionId, "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae")
        XCTAssertTrue(result.renderer.finished)
        XCTAssertNil(result.renderer.failure)
    }

    func testAResumedRunDoesNotAnnounceTheSessionAgain() throws {
        let result = render(try fixture("resume-run"), known: "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae")
        XCTAssertEqual(result.output, [
            #"{"name": "read", "arguments": {"file_path": "a.txt"}}"#,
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
        XCTAssertEqual(result, ["dsh session s-1", "reading", "· step 2", "done", "· tokens 40 in, 5 out"])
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
        XCTAssertEqual(result.output, ["only here"])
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

    func testAnEventOfAnUnknownTypeIsNamed() {
        let result = render([#"{"type":"tool_call","name":"read"}"#], known: "s-1")
        XCTAssertEqual(result.output, [#"· dsh event "tool_call""#])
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
