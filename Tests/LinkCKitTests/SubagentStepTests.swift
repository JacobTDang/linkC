import XCTest
@testable import LinkCKit

/// A Claude session's running subagents, each by the name it was given and the step its own
/// transcript (`<session>/subagents/agent-<id>.jsonl`, tied to its spawn by `<id>.meta.json`) is on.
@MainActor
final class SubagentStepTests: XCTestCase {
    private var dir: URL!
    private var transcript: URL { dir.appendingPathComponent("made-up-session.jsonl") }
    private var subagents: URL { dir.appendingPathComponent("made-up-session/subagents") }
    /// Two minutes after the fixtures' spawns (2026-08-18T04:00:00Z), so none of them has gone stale.
    private let soon = Date(timeIntervalSince1970: 1787025720)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-substeps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func spawn(_ id: String, _ description: String) -> String {
        #"{"type":"assistant","isSidechain":false,"timestamp":"2026-08-18T04:00:00Z","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"Agent","input":{"description":"\#(description)","subagent_type":"Explore"}}]}}"#
    }

    private func result(_ id: String) -> String {
        #"{"type":"user","isSidechain":false,"timestamp":"2026-08-18T04:05:00Z","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"done"}]}}"#
    }

    private func sidechainRead(_ file: String) -> String {
        #"{"type":"assistant","isSidechain":true,"agentId":"x","timestamp":"2026-08-18T04:01:00Z","message":{"content":[{"type":"tool_use","id":"s\#(file.count)","name":"Read","input":{"file_path":"/p/\#(file)"}}]}}"#
    }

    private func write(_ lines: [String], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func subagent(_ agentId: String, spawnedBy toolUseId: String, lines: [String]) throws {
        try write([#"{"agentType":"Explore","description":"ignored","toolUseId":"\#(toolUseId)"}"#],
                  to: subagents.appendingPathComponent("agent-\(agentId).meta.json"))
        try write(lines, to: subagents.appendingPathComponent("agent-\(agentId).jsonl"))
    }

    private func tracker() -> UsageTracker {
        let tracker = UsageTracker()
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        return tracker
    }

    func testARunningSubagentShowsItsNameAndTheStepItsTranscriptIsOn() throws {
        try write([spawn("toolu_A", "Survey the readers")], to: transcript)
        try subagent("aaa", spawnedBy: "toolu_A", lines: [sidechainRead("One.swift"), sidechainRead("Two.swift")])
        let tracker = tracker()

        tracker.refreshSession("S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon), [.init(name: "Survey the readers", step: "⊙ Two.swift")])
    }

    /// The step follows the subagent's transcript as it grows.
    func testTheStepMovesAsTheSubagentWorks() throws {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try subagent("aaa", spawnedBy: "toolu_A", lines: [sidechainRead("One.swift")])
        let tracker = tracker()
        tracker.refreshSession("S1")

        let handle = try FileHandle(forWritingTo: subagents.appendingPathComponent("agent-aaa.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((sidechainRead("Three.swift") + "\n").utf8))
        try handle.close()
        tracker.refreshSession("S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), ["⊙ Three.swift"])
    }

    /// One whose transcript is not there yet still shows by name; a finished one does not show.
    func testASubagentWithNoTranscriptYetShowsByNameAndAFinishedOneNotAtAll() throws {
        try write([spawn("toolu_A", "Plan the change"), spawn("toolu_B", "Already done"), result("toolu_B")], to: transcript)
        try subagent("bbb", spawnedBy: "toolu_B", lines: [sidechainRead("Gone.swift")])
        let tracker = tracker()

        tracker.refreshSession("S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon), [.init(name: "Plan the change", step: nil)])
    }

    // MARK: - Reading the folder only when it changes

    private func setFolderModified(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: subagents.path)
    }

    private let aMinuteAgo = Date(timeIntervalSinceReferenceDate: (Date().timeIntervalSinceReferenceDate - 60).rounded(.down))

    /// While a running subagent has no meta file yet, every hook event looks for one. The folder is
    /// listed again only once its modification time moves, as it does when a file is added.
    func testTheFolderIsReadAgainOnlyWhenItChanges() throws {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try subagent("zzz", spawnedBy: "toolu_Z", lines: [sidechainRead("Other.swift")])
        try setFolderModified(aMinuteAgo)
        let tracker = tracker()
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), [nil])

        try subagent("aaa", spawnedBy: "toolu_A", lines: [sidechainRead("One.swift")])
        try setFolderModified(aMinuteAgo)
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), [nil], "an unchanged folder is not listed again")

        try setFolderModified(aMinuteAgo.addingTimeInterval(30))
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), ["⊙ One.swift"])
    }

    /// A meta file names the tool_use that spawned it when it is made, and that never changes: each
    /// one is decoded once, however many times the folder is listed.
    func testEachMetaFileIsDecodedOnce() throws {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try subagent("aaa", spawnedBy: "toolu_Z", lines: [sidechainRead("One.swift")])
        try setFolderModified(aMinuteAgo)
        let tracker = tracker()
        tracker.refreshSession("S1")

        // Rewritten in place to name a running spawn, then the folder changes for another file.
        try write([#"{"agentType":"Explore","description":"ignored","toolUseId":"toolu_A"}"#],
                  to: subagents.appendingPathComponent("agent-aaa.meta.json"))
        try subagent("bbb", spawnedBy: "toolu_B", lines: [sidechainRead("Two.swift")])
        try setFolderModified(aMinuteAgo.addingTimeInterval(30))
        tracker.refreshSession("S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), [nil])
    }

    /// A meta file caught half written is read again, rather than left out for good.
    func testAMetaFileThatCouldNotBeReadIsReadAgain() throws {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try write([#"{"agentType":"Explo"#], to: subagents.appendingPathComponent("agent-aaa.meta.json"))
        try write([sidechainRead("One.swift")], to: subagents.appendingPathComponent("agent-aaa.jsonl"))
        try setFolderModified(aMinuteAgo)
        let tracker = tracker()
        tracker.refreshSession("S1")
        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), [nil])

        try write([#"{"agentType":"Explore","description":"ignored","toolUseId":"toolu_A"}"#],
                  to: subagents.appendingPathComponent("agent-aaa.meta.json"))
        try setFolderModified(aMinuteAgo)
        tracker.refreshSession("S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon).map(\.step), ["⊙ One.swift"])
    }

    // MARK: - What has been said of an unreadable meta file

    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
        var metaFiles: Int { all.filter { $0.contains("meta file") }.count }
    }

    /// A running subagent whose meta file is caught half written, and never finished.
    private func trackerWithATornMetaFile(said: Said) throws -> UsageTracker {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try write([#"{"agentType":"Explo"#], to: subagents.appendingPathComponent("agent-aaa.meta.json"))
        let tracker = UsageTracker(log: { said.append($0) })
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        return tracker
    }

    func testAMetaFileThatCannotBeReadIsSaidOnce() throws {
        let said = Said()
        let tracker = try trackerWithATornMetaFile(said: said)

        tracker.refreshSession("S1")
        tracker.refreshSession("S1")

        XCTAssertEqual(said.metaFiles, 1, said.all.joined(separator: "\n"))
        XCTAssertTrue(said.all.first?.contains("agent-aaa.meta.json") == true)
    }

    /// What is said of a folder is forgotten when the folder goes, so the same failure, when it
    /// comes back there, is news again; the folder going is not itself a failure.
    func testAFolderThatWentIsForgottenAndItsFailureIsNewWhenItComesBack() throws {
        let said = Said()
        let tracker = try trackerWithATornMetaFile(said: said)
        tracker.refreshSession("S1")
        XCTAssertEqual(said.metaFiles, 1)

        try FileManager.default.removeItem(at: subagents)
        tracker.refreshSession("S1")
        XCTAssertEqual(said.all.count, 1, "a folder that went is not said: \(said.all)")

        try write([#"{"agentType":"Explo"#], to: subagents.appendingPathComponent("agent-aaa.meta.json"))
        tracker.refreshSession("S1")
        XCTAssertEqual(said.metaFiles, 2)
    }

    /// What is said of a session goes with the session.
    func testWhatWasSaidOfASessionIsForgottenWhenItEnds() throws {
        let said = Said()
        let tracker = try trackerWithATornMetaFile(said: said)
        tracker.refreshSession("S1")
        XCTAssertEqual(said.metaFiles, 1)

        tracker.unbind(sessionId: "S1")
        // The same session again on the same files; the transcript is shorter, so it is read from the start.
        try write([spawn("toolu_A", "S")], to: transcript)
        tracker.bind(sessionId: "S1", transcriptPath: transcript.path)
        tracker.refreshSession("S1")

        XCTAssertEqual(said.metaFiles, 2)
    }

    func testUnbindDropsTheSubagentSteps() throws {
        try write([spawn("toolu_A", "Survey")], to: transcript)
        try subagent("aaa", spawnedBy: "toolu_A", lines: [sidechainRead("One.swift")])
        let tracker = tracker()
        tracker.refreshSession("S1")

        tracker.unbind(sessionId: "S1")

        XCTAssertEqual(tracker.sessionSubagentSteps("S1", now: soon), [])
    }
}
