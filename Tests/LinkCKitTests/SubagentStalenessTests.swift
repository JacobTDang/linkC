import XCTest
@testable import LinkCKit

/// A spawn that never completes (a crashed subagent, a resumed transcript with an unmatched spawn) must not
/// count as running forever: a run counts only while its own transcript has grown within
/// `UsageTracker.subagentStaleAfter`, or, with no transcript, for that long after its spawn.
@MainActor
final class SubagentStalenessTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var transcript: URL { dir.appendingPathComponent("session.jsonl") }
    private var subagents: URL { dir.appendingPathComponent("session/subagents") }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-stale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func spawn(_ id: String, at date: Date) -> String {
        #"{"type":"assistant","timestamp":"\#(date.formatted(.iso8601))","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Agent","input":{"description":"job \#(id)","subagent_type":"Explore"}}]}}"#
    }

    private func tracker(spawns: [(id: String, at: Date)]) throws -> UsageTracker {
        try (spawns.map { spawn($0.id, at: $0.at) }.joined(separator: "\n") + "\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        let tracker = UsageTracker()
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        tracker.refreshSession("S1")
        return tracker
    }

    /// The subagent's own transcript, last written at `modified`.
    private func subagentTranscript(_ agentId: String, spawnedBy toolUseId: String, modified: Date) throws {
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try #"{"agentType":"Explore","toolUseId":"\#(toolUseId)"}"#
            .write(to: subagents.appendingPathComponent("agent-\(agentId).meta.json"), atomically: true, encoding: .utf8)
        try touch(agentId, modified: modified, create: true)
    }

    private func touch(_ agentId: String, modified: Date, create: Bool = false) throws {
        let file = subagents.appendingPathComponent("agent-\(agentId).jsonl")
        if create { try "\n".write(to: file, atomically: true, encoding: .utf8) }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    func testTheStalenessIsTenMinutes() {
        XCTAssertEqual(UsageTracker.subagentStaleAfter, 600)
    }

    /// A run with no transcript file counts only for ten minutes after its spawn.
    func testARunWithNoTranscriptCountsOnlyForTenMinutesAfterItsSpawn() throws {
        let tracker = try tracker(spawns: [("toolu_A", t0)])
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(60)), 1)
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(599)), 1)
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(600)), 0, "stale: no completion, no transcript, ten minutes")
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(3 * 3600)), 0)
    }

    /// A run whose own transcript keeps growing keeps counting, however long ago it was spawned; one
    /// that stops growing for ten minutes does not.
    func testARunWhoseTranscriptKeepsGrowingKeepsCounting() throws {
        let tracker = try tracker(spawns: [("toolu_A", t0)])
        try subagentTranscript("aaa", spawnedBy: "toolu_A", modified: t0.addingTimeInterval(20 * 60))
        tracker.refreshSession("S1")
        let now = t0.addingTimeInterval(25 * 60)
        XCTAssertEqual(tracker.runningSubagents("S1", now: now), 1, "spawned 25 minutes ago, written 5 minutes ago")
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(29 * 60 + 59)), 1)
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(30 * 60)), 0, "ten minutes without growth")

        try touch("aaa", modified: t0.addingTimeInterval(29 * 60))
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(30 * 60)), 1, "it grew again")
    }

    func testOnlyTheStaleRunsDropOut() throws {
        let tracker = try tracker(spawns: [("toolu_A", t0), ("toolu_B", t0.addingTimeInterval(8 * 60))])
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(9 * 60)), 2)
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(11 * 60)), 1, "the first went stale, the second is 3 minutes old")
        XCTAssertEqual(tracker.runningSubagents("S1", now: t0.addingTimeInterval(19 * 60)), 0)
    }

    /// The names the card lists follow the same count.
    func testAStaleRunIsLeftOutOfTheSteps() throws {
        let tracker = try tracker(spawns: [("toolu_A", t0)])
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: t0.addingTimeInterval(60)).map(\.name), ["job toolu_A"])
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: t0.addingTimeInterval(601)), [])
    }

    /// For the worker reaper's idle clock: the moment the count reached zero, which for a run that went
    /// stale is the moment it did; nil while one still counts.
    func testAStaleRunEndsAtTheMomentItWentStale() throws {
        let tracker = try tracker(spawns: [("toolu_A", t0)])
        XCTAssertNil(tracker.subagentsEndedAt("S1", now: t0.addingTimeInterval(599)), "still counts")
        XCTAssertEqual(tracker.subagentsEndedAt("S1", now: t0.addingTimeInterval(3 * 3600)), t0.addingTimeInterval(600))

        try subagentTranscript("aaa", spawnedBy: "toolu_A", modified: t0.addingTimeInterval(20 * 60))
        tracker.refreshSession("S1")
        XCTAssertNil(tracker.subagentsEndedAt("S1", now: t0.addingTimeInterval(29 * 60)), "its transcript grew 9 minutes ago")
        XCTAssertEqual(tracker.subagentsEndedAt("S1", now: t0.addingTimeInterval(3 * 3600)), t0.addingTimeInterval(30 * 60),
                       "ten minutes after its transcript last grew")
    }
}
