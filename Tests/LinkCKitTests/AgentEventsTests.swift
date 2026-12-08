import XCTest
@testable import LinkCKit

/// Subagent activity parsed from the session transcript: spawns carry description + type;
/// completion is either a real tool_result (sync agents) or a task-notification naming the
/// tool-use id (async agents — their immediate tool_result is just launch metadata).
final class AgentEventsTests: XCTestCase {

    private let spawnLine = """
    {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[\
    {"type":"tool_use","id":"toolu_A","name":"Agent",\
    "input":{"description":"Survey local Claude config surface","subagent_type":"Explore","prompt":"..."}}]}}
    """

    func testSpawnParsed() throws {
        let events = AgentEvents.parse(line: spawnLine)
        XCTAssertEqual(events, [.spawned(
            toolUseId: "toolu_A",
            description: "Survey local Claude config surface",
            type: "Explore",
            at: Date(timeIntervalSince1970: 1_784_779_200)
        )])
    }

    func testAsyncLaunchResultIsNotCompletion() {
        let line = """
        {"type":"user","timestamp":"2026-07-23T04:00:01Z","message":{"content":[\
        {"type":"tool_result","tool_use_id":"toolu_A","content":[{"type":"text",\
        "text":"Async agent launched successfully. (This tool result is internal metadata)"}]}]}}
        """
        XCTAssertTrue(AgentEvents.parse(line: line).isEmpty)
    }

    func testSyncToolResultCompletes() throws {
        let line = """
        {"type":"user","timestamp":"2026-07-23T04:05:00Z","message":{"content":[\
        {"type":"tool_result","tool_use_id":"toolu_A","content":[{"type":"text",\
        "text":"Here is the exploration report: 42 findings."}]}]}}
        """
        let events = AgentEvents.parse(line: line)
        XCTAssertEqual(events.count, 1)
        guard let first = events.first else { return XCTFail("no events parsed") }
        guard case .completed(let id, let result, _) = first else { return XCTFail() }
        XCTAssertEqual(id, "toolu_A")
        XCTAssertEqual(result, "Here is the exploration report: 42 findings.")
    }

    func testTaskNotificationCompletes() throws {
        let line = """
        {"type":"user","timestamp":"2026-07-23T04:08:00Z","message":{"content":\
        "[SYSTEM NOTIFICATION]\\n<task-notification>\\n<tool-use-id>toolu_A</tool-use-id>\\n\
        <status>completed</status>\\n<result>The full agent report body.</result>\\n</task-notification>"}}
        """
        let events = AgentEvents.parse(line: line)
        XCTAssertEqual(events.count, 1)
        guard let first = events.first else { return XCTFail("no events parsed") }
        guard case .completed(let id, let result, _) = first else { return XCTFail() }
        XCTAssertEqual(id, "toolu_A")
        XCTAssertEqual(result, "The full agent report body.")
    }

    func testGarbageAndUnrelatedLinesAreEmpty() {
        XCTAssertTrue(AgentEvents.parse(line: "not json").isEmpty)
        XCTAssertTrue(AgentEvents.parse(line: #"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#).isEmpty)
    }

    func testStringContentToolResultCompletes() throws {
        // Real transcripts sometimes carry tool_result content as a bare string, not a block array.
        let line = """
        {"type":"user","timestamp":"2026-07-23T04:05:00Z","message":{"content":[\
        {"type":"tool_result","tool_use_id":"toolu_A","content":"plain string result"}]}}
        """
        let events = AgentEvents.parse(line: line)
        XCTAssertEqual(events.count, 1)
        guard let first = events.first else { return XCTFail("no events parsed") }
        guard case .completed(let id, let result, _) = first else { return XCTFail() }
        XCTAssertEqual(id, "toolu_A")
        XCTAssertEqual(result, "plain string result")
    }

    func testMalformedBlockDoesNotDropSiblings() throws {
        // One undecodable block (input as a bare string) must not erase the whole line's events.
        let line = """
        {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[\
        {"type":"tool_use","id":"toolu_X","name":"Agent","input":"garbage-shape"},\
        {"type":"tool_use","id":"toolu_A","name":"Agent",\
        "input":{"description":"Survey","subagent_type":"Explore"}}]}}
        """
        let events = AgentEvents.parse(line: line)
        XCTAssertEqual(events.count, 1)
        guard let first = events.first else { return XCTFail("no events parsed") }
        guard case .spawned(let id, let description, _, _) = first else { return XCTFail() }
        XCTAssertEqual(id, "toolu_A")
        XCTAssertEqual(description, "Survey")
    }

    func testEmptyToolResultStillCompletes() throws {
        // A completion with no text is still a completion — dropping it strands the run as "running".
        let line = """
        {"type":"user","timestamp":"2026-07-23T04:05:00Z","message":{"content":[\
        {"type":"tool_result","tool_use_id":"toolu_A","content":[]}]}}
        """
        let events = AgentEvents.parse(line: line)
        XCTAssertEqual(events.count, 1)
        guard let first = events.first else { return XCTFail("no events parsed") }
        guard case .completed(let id, let result, _) = first else { return XCTFail() }
        XCTAssertEqual(id, "toolu_A")
        XCTAssertNil(result)
    }

    func testAssemblerPairsSpawnsWithCompletions() {
        var assembler = AgentAssembler()
        let t0 = Date(timeIntervalSince1970: 1_784_692_800)
        assembler.feed([
            .spawned(toolUseId: "toolu_A", description: "Survey", type: "Explore", at: t0),
            .spawned(toolUseId: "toolu_B", description: "Design", type: "Plan", at: t0.addingTimeInterval(10)),
        ])
        assembler.feed([.completed(toolUseId: "toolu_A", resultText: "done!", at: t0.addingTimeInterval(120))])

        XCTAssertEqual(assembler.runs.count, 2)
        let a = assembler.runs.first { $0.id == "toolu_A" }!
        XCTAssertFalse(a.isRunning)
        XCTAssertEqual(a.resultText, "done!")
        XCTAssertEqual(a.endedAt, t0.addingTimeInterval(120))
        XCTAssertTrue(assembler.runs.first { $0.id == "toolu_B" }!.isRunning)
        // Completion for an unknown id is a quiet no-op.
        assembler.feed([.completed(toolUseId: "toolu_ghost", resultText: nil, at: t0)])
        XCTAssertEqual(assembler.runs.count, 2)
    }

    func testEndAllRunningSweepsOpenRuns() {
        var assembler = AgentAssembler()
        let t0 = Date(timeIntervalSince1970: 1_784_692_800)
        assembler.feed([
            .spawned(toolUseId: "toolu_A", description: "Survey", type: "Explore", at: t0),
            .spawned(toolUseId: "toolu_B", description: "Design", type: "Plan", at: t0),
        ])
        assembler.feed([.completed(toolUseId: "toolu_A", resultText: "done", at: t0.addingTimeInterval(60))])

        assembler.endAllRunning(at: t0.addingTimeInterval(90))

        let a = assembler.runs.first { $0.id == "toolu_A" }!
        XCTAssertEqual(a.endedAt, t0.addingTimeInterval(60), "already-ended runs keep their real end")
        XCTAssertFalse(a.endedBySweep, "the already-completed run keeps false")
        let b = assembler.runs.first { $0.id == "toolu_B" }!
        XCTAssertFalse(b.isRunning)
        XCTAssertEqual(b.endedAt, t0.addingTimeInterval(90))
        XCTAssertNil(b.resultText)
        XCTAssertTrue(b.endedBySweep, "the sweep-ended run is flagged")
    }

    func testLateCompletionFillsSweptRun() {
        var assembler = AgentAssembler()
        let t0 = Date(timeIntervalSince1970: 1_784_692_800)
        assembler.feed([.spawned(toolUseId: "toolu_A", description: "Survey", type: "Explore", at: t0)])
        assembler.endAllRunning(at: t0.addingTimeInterval(90))
        assembler.feed([.completed(toolUseId: "toolu_A", resultText: "late report", at: t0.addingTimeInterval(120))])

        XCTAssertEqual(assembler.runs[0].resultText, "late report", "the body we were missing arrives")
        XCTAssertEqual(assembler.runs[0].endedAt, t0.addingTimeInterval(120), "the real completion overwrites the sweep stamp")
        XCTAssertFalse(assembler.runs[0].endedBySweep, "a real completion clears the sweep flag")
    }

    func testRealCompletionThenDuplicateKeepsFirstEnd() {
        var assembler = AgentAssembler()
        let t0 = Date(timeIntervalSince1970: 1_784_692_800)
        assembler.feed([.spawned(toolUseId: "toolu_A", description: "Survey", type: "Explore", at: t0)])
        assembler.feed([.completed(toolUseId: "toolu_A", resultText: "done", at: t0.addingTimeInterval(60))])
        assembler.feed([.completed(toolUseId: "toolu_A", resultText: "dupe", at: t0.addingTimeInterval(120))])

        XCTAssertEqual(assembler.runs[0].endedAt, t0.addingTimeInterval(60), "the first real end is kept")
        XCTAssertEqual(assembler.runs[0].resultText, "done", "a duplicate completion does not overwrite the first result")
    }
}

/// The tracker-level sweep: refresh reads the spawn from the transcript; the sweep then
/// ends anything the transcript never closed out.
final class AgentSweepTrackerTests: XCTestCase {
    @MainActor
    func testSweepEndsRunningAgents() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("t.jsonl")
        let spawn = """
        {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[\
        {"type":"tool_use","id":"toolu_A","name":"Agent",\
        "input":{"description":"Survey","subagent_type":"Explore","prompt":"..."}}]}}
        """
        try (spawn + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let tracker = UsageTracker()
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        tracker.refreshSession("S1")
        XCTAssertTrue(tracker.sessionAgents("S1").contains(where: \.isRunning))

        tracker.sweepAgents("S1", at: Date(timeIntervalSince1970: 1_784_779_260))

        let runs = tracker.sessionAgents("S1")
        XCTAssertEqual(runs.count, 1)
        XCTAssertFalse(runs[0].isRunning)
        XCTAssertEqual(runs[0].endedAt, Date(timeIntervalSince1970: 1_784_779_260))
    }
}

/// Compact ages for time-in-state and agent rows: seconds under a minute, then minutes, then hours.
final class AgeFormatTests: XCTestCase {
    func testCompact() {
        XCTAssertEqual(AgeFormat.compact(5), "5s")
        XCTAssertEqual(AgeFormat.compact(59), "59s")
        XCTAssertEqual(AgeFormat.compact(60), "1m")
        XCTAssertEqual(AgeFormat.compact(59 * 60), "59m")
        XCTAssertEqual(AgeFormat.compact(3600), "1h")
        XCTAssertEqual(AgeFormat.compact(26 * 3600), "26h")
        XCTAssertEqual(AgeFormat.compact(-5), "0s", "clock skew clamps to zero")
    }

    /// Uptime needs days and weeks — an instance created 17 days ago must not read "408h".
    func testLongSpan() {
        XCTAssertEqual(AgeFormat.longSpan(90 * 60), "1h")
        XCTAssertEqual(AgeFormat.longSpan(23 * 3600), "23h")
        XCTAssertEqual(AgeFormat.longSpan(24 * 3600), "1d")
        XCTAssertEqual(AgeFormat.longSpan(17 * 24 * 3600), "2w 3d")
        XCTAssertEqual(AgeFormat.longSpan(14 * 24 * 3600), "2w")
        XCTAssertEqual(AgeFormat.longSpan(6 * 24 * 3600), "6d")
        XCTAssertEqual(AgeFormat.longSpan(-5), "0m", "clock skew clamps to zero")
    }
}

/// Session state transitions stamp when they happened — the "needs permission · 4m" number.
final class StateAgeTests: XCTestCase {
    func testReducerStampsOnlyRealTransitions() {
        let t0 = Date(timeIntervalSince1970: 1_784_692_800)
        let t1 = t0.addingTimeInterval(300)
        var session = Session(id: "L1", cwd: "/tmp", title: "t", state: .working)

        let event = HookEvent(kind: .notificationPermission, linkcSessionId: "L1", claudeSessionId: nil, cwd: nil)
        (session, _) = SessionReducer.apply(event, to: session, now: t0)
        XCTAssertEqual(session.state, .waitingPermission)
        XCTAssertEqual(session.stateChangedAt, t0)

        // The same state arriving again must NOT reset the clock.
        (session, _) = SessionReducer.apply(event, to: session, now: t1)
        XCTAssertEqual(session.stateChangedAt, t0, "re-asserted state keeps the original timestamp")
    }

    // MARK: - The subagents menu's titles

    func testMenuTitleNamesTheTypeAndDescriptionAndAgesAFinishedRun() {
        let start = Date(timeIntervalSince1970: 1_784_692_800)
        var run = AgentRun(id: "t", description: "Search docs", type: "Explore", startedAt: start)
        run.endedAt = start.addingTimeInterval(125)
        XCTAssertEqual(run.menuTitle(now: start.addingTimeInterval(900)), "Explore · Search docs · 2m")
    }

    func testMenuTitleMarksARunningRunAndAgesItToNow() {
        let start = Date(timeIntervalSince1970: 1_784_692_800)
        let run = AgentRun(id: "t", description: "Search docs", type: nil, startedAt: start)
        XCTAssertEqual(run.menuTitle(now: start.addingTimeInterval(30)), "● Search docs · 30s")
    }

    func testMenuTitleMarksARunningRunWithTheGlyphItIsGiven() {
        let start = Date(timeIntervalSince1970: 1_784_692_800)
        var run = AgentRun(id: "t", description: "Search docs", type: nil, startedAt: start)
        XCTAssertEqual(run.menuTitle(now: start.addingTimeInterval(30), runningGlyph: "▶"), "▶ Search docs · 30s")
        run.endedAt = start.addingTimeInterval(60)
        XCTAssertEqual(run.menuTitle(now: start.addingTimeInterval(90), runningGlyph: "▶"), "Search docs · 1m", "a finished run has no marker")
    }

    func testMenuTitleCallsARunWithNoTypeAndNoDescriptionASubagent() {
        let start = Date(timeIntervalSince1970: 1_784_692_800)
        var run = AgentRun(id: "t", description: "", type: nil, startedAt: start)
        run.endedAt = start.addingTimeInterval(120)
        XCTAssertEqual(run.menuTitle(now: start.addingTimeInterval(500)), "subagent · 2m")
        XCTAssertEqual(AgentRun(id: "u", description: "", type: "", startedAt: start).menuTitle(now: start), "● subagent · 0s")
    }
}
