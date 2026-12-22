import XCTest
@testable import LinkCKit

/// Claude's named teammates: the spawn's result only says they were launched, they outlive the parent's turns,
/// and their own transcript (`agent-<agent id>.jsonl`) says when a turn of theirs starts and ends.
@MainActor
final class TeammateRunTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var transcript: URL { dir.appendingPathComponent("session.jsonl") }
    private var subagents: URL { dir.appendingPathComponent("session/subagents") }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-teammate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private func stamp(_ seconds: TimeInterval) -> String { at(seconds).formatted(.iso8601) }

    private func spawn(_ id: String, name: String, type: String = "cinematographer") -> String {
        #"{"type":"assistant","timestamp":"\#(stamp(0))","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Agent","input":{"description":"Frame the fight","name":"\#(name)","subagent_type":"\#(type)"}}]}}"#
    }

    private func launched(_ id: String, agentId: String, name: String) -> String {
        #"{"type":"user","timestamp":"\#(stamp(1))","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":[{"type":"text","text":"Spawned successfully. (internal)\nagent_id: \#(agentId)\nname: \#(name)\nThe agent is now running and will receive instructions via mailbox."}]}]}}"#
    }

    private func tool(_ file: String, _ seconds: TimeInterval) -> String {
        #"{"type":"assistant","isSidechain":true,"timestamp":"\#(stamp(seconds))","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t\#(Int(seconds))","name":"Read","input":{"file_path":"/p/\#(file)"}}]}}"#
    }

    private func turnEnd(_ seconds: TimeInterval) -> String {
        #"{"type":"assistant","isSidechain":true,"timestamp":"\#(stamp(seconds))","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}}"#
    }

    private func message(_ text: String, _ seconds: TimeInterval) -> String {
        #"{"type":"user","isSidechain":true,"timestamp":"\#(stamp(seconds))","message":{"content":"\#(text)"}}"#
    }

    private func teammate(_ agentId: String, _ lines: [String], modified: TimeInterval) throws {
        let file = subagents.appendingPathComponent("agent-\(agentId).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: at(modified)], ofItemAtPath: file.path)
    }

    private func tracker(_ lines: [String]) throws -> UsageTracker {
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        let tracker = UsageTracker()
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        tracker.refreshSession("S1")
        return tracker
    }

    private let frames = "aframes-1f"
    private func framesSpawned() -> [String] { [spawn("toolu_A", name: "frames"), launched("toolu_A", agentId: frames, name: "frames")] }

    func testALaunchedTeammateIsRunningWithItsNameTypeAndStep() throws {
        try teammate(frames, [message("go", 2), tool("shots.json", 60)], modified: 60)
        let tracker = try tracker(framesSpawned())
        XCTAssertEqual(tracker.sessionSubagentRuns("S1", now: at(90)), [
            SessionSubagent(id: "toolu_A", name: "frames", title: "Frame the fight", type: "cinematographer",
                            step: "⊙ shots.json", startedAt: t0, activeAt: at(60)),
        ])
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(90)), 1)
    }

    func testATeammateThatEndedItsTurnIsNotRunningAndRunsAgainWhenItIsWrittenTo() throws {
        try teammate(frames, [message("go", 2), tool("shots.json", 60), turnEnd(70), #"{"type":"attachment","timestamp":"\#(stamp(71))"}"#], modified: 71)
        let tracker = try tracker(framesSpawned())
        XCTAssertEqual(tracker.sessionSubagentRuns("S1", now: at(90)), [])
        XCTAssertEqual(tracker.subagentsEndedAt("S1", now: at(90)), at(70))

        let handle = try FileHandle(forWritingTo: subagents.appendingPathComponent("agent-\(frames).jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((message("one more shot", 100) + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: at(100)], ofItemAtPath: subagents.appendingPathComponent("agent-\(frames).jsonl").path)
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(101)), 1)
    }

    func testAnInterruptedTeammateIsNotRunning() throws {
        try teammate(frames, [tool("shots.json", 60), message("[Request interrupted by user]", 65)], modified: 65)
        XCTAssertEqual(try tracker(framesSpawned()).runningSubagents("S1", now: at(90)), 0)
    }

    /// The parent's next prompt ends nothing of a teammate's.
    func testTheParentsNextPromptDoesNotEndATeammate() throws {
        try teammate(frames, [tool("shots.json", 60)], modified: 60)
        let tracker = try tracker(framesSpawned())
        tracker.sweepAgents("S1", at: at(80))
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(90)), 1)
    }

    func testATeammateThatWentQuietMidTurnGoesStale() throws {
        try teammate(frames, [tool("shots.json", 60)], modified: 60)
        let tracker = try tracker(framesSpawned())
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(659)), 1)
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(661)), 0)
    }

    func testTheSameSpawnReadTwiceIsOneTeammate() throws {
        try teammate(frames, [tool("shots.json", 60)], modified: 60)
        XCTAssertEqual(try tracker(framesSpawned() + framesSpawned()).sessionSubagentRuns("S1", now: at(90))?.count, 1)
    }

    /// No transcript bound: linkC cannot say, which is not the same as none.
    func testASessionWithNoTranscriptSaysNothingRatherThanNone() throws {
        XCTAssertNil(UsageTracker().sessionSubagentRuns("S1", now: t0))
        XCTAssertEqual(try tracker([message("hi", 0)]).sessionSubagentRuns("S1", now: t0), [])
    }

    /// A background agent the parent's next prompt swept, but whose own transcript grows after it, is alive.
    func testASweptBackgroundAgentWhoseTranscriptStillGrowsRunsAgain() throws {
        let tracker = try tracker([spawn("toolu_B", name: "x")])
        try #"{"toolUseId":"toolu_B"}"#.write(to: subagents.appendingPathComponent("agent-b.meta.json"), atomically: true, encoding: .utf8)
        try teammate("b", [tool("one.json", 60)], modified: 60)
        tracker.refreshSession("S1")
        tracker.sweepAgents("S1", at: at(80))
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.runningSubagents("S1", now: at(90)), 0, "nothing written since the sweep")
        try teammate("b", [tool("one.json", 60), tool("two.json", 100)], modified: 100)
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.sessionSubagentRuns("S1", now: at(101))?.map(\.step), ["⊙ two.json"])
    }

    /// Later spawns push finished runs out of the list, never one that still works.
    func testATeammateIsKeptHoweverManyAgentsCameAfterIt() throws {
        try teammate(frames, [tool("shots.json", 60)], modified: 60)
        let later = (0..<40).flatMap { index in
            [spawn("toolu_\(index)", name: "n"),
             #"{"type":"user","timestamp":"\#(stamp(2))","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_\#(index)","content":"done"}]}}"#]
        }
        let tracker = try tracker(framesSpawned() + later)
        XCTAssertEqual(tracker.sessionSubagentRuns("S1", now: at(90))?.map(\.name), ["frames"])
        XCTAssertEqual(tracker.sessionAgents("S1").count, 30)
    }

    /// One killed mid turn never ends its turn: the list of agents lets it go when it goes stale.
    func testATeammateKilledMidTurnLeavesTheVisibleAgents() throws {
        try teammate(frames, [tool("shots.json", 60)], modified: 60)
        let tracker = try tracker(framesSpawned())
        XCTAssertEqual(tracker.visibleAgents("S1", now: at(90)).map(\.name), ["frames"])
        XCTAssertEqual(tracker.visibleAgents("S1", now: at(661)), [])
    }

    /// A long transcript is read from its tail: the first read of one can be 100 MB.
    func testOnlyTheTailOfALongTranscriptIsRead() throws {
        let long = String(repeating: "x", count: UsageTracker.subagentFirstRead)
        try teammate(frames, [turnEnd(10), message(long, 20), tool("shots.json", 60)], modified: 60)
        XCTAssertEqual(try tracker(framesSpawned()).sessionSubagentRuns("S1", now: at(90))?.map(\.step), ["⊙ shots.json"])
    }
}
