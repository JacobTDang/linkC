import XCTest
@testable import LinkCKit

/// Hook events and the panel refresh all live transcripts on the main actor. Once their files have
/// not changed, that work should be metadata probes, not another open/seek/read of every parent and
/// subagent transcript.
@MainActor
final class UsageRefreshCostTests: XCTestCase {
    private static let sessionCount = 8
    private static let subagentsPerSession = 3
    private static let ticks = 80
    private static let unchangedShareOfChangedCost = 0.55

    private var root: URL!
    private var transcriptFiles: [URL] = []
    private var tracker: UsageTracker!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-usage-cost-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tracker = UsageTracker()

        for session in 0..<Self.sessionCount {
            let parent = root.appendingPathComponent("session-\(session).jsonl")
            let children = root.appendingPathComponent("session-\(session)/subagents")
            try FileManager.default.createDirectory(at: children, withIntermediateDirectories: true)
            var spawns: [String] = []
            for agent in 0..<Self.subagentsPerSession {
                let tool = "toolu_\(session)_\(agent)"
                spawns.append(
                    #"{"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[{"type":"tool_use","id":"\#(tool)","name":"Agent","input":{"description":"Map the code","subagent_type":"Explore"}}]}}"#
                )
                let meta = children.appendingPathComponent("agent-\(agent).meta.json")
                try #"{"toolUseId":"\#(tool)"}"#.write(to: meta, atomically: true, encoding: .utf8)
                let child = children.appendingPathComponent("agent-\(agent).jsonl")
                try Self.sidechainRead.write(to: child, atomically: true, encoding: .utf8)
                transcriptFiles.append(child)
            }
            try (spawns.joined(separator: "\n") + "\n").write(to: parent, atomically: true, encoding: .utf8)
            transcriptFiles.append(parent)
            tracker.bind(sessionId: "S\(session)", transcriptPath: parent.path)
            tracker.refreshSession("S\(session)")
        }
    }

    override func tearDown() async throws {
        tracker = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private static let sidechainRead =
        #"{"type":"assistant","isSidechain":true,"timestamp":"2026-07-23T04:01:00Z","message":{"content":[{"type":"tool_use","id":"read","name":"Read","input":{"file_path":"/p/A.swift"}}]}}"# + "\n"

    private func refreshAll() {
        for session in 0..<Self.sessionCount { tracker.refreshSession("S\(session)") }
    }

    /// Changing only mtime makes every transcript require another look without adding JSON parsing
    /// to the baseline. Before the stamp guard, changed and unchanged passes both open every file;
    /// afterward an unchanged pass only stats them.
    func testUnchangedRefreshesCostFarLessThanFilesThatNeedAnotherLook() throws {
        var unchanged: TimeInterval = 0
        var changed: TimeInterval = 0
        for tick in 1...Self.ticks {
            unchanged += ThreadCPUTime.elapsed { refreshAll() }
            let date = Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(tick))
            for file in transcriptFiles {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            }
            changed += ThreadCPUTime.elapsed { refreshAll() }
        }

        XCTAssertGreaterThan(changed, 0, "the changed-file baseline measured nothing")
        XCTAssertLessThan(
            unchanged / changed, Self.unchangedShareOfChangedCost,
            "\(Self.ticks) passes over \(Self.sessionCount) sessions: unchanged took \(unchanged)s CPU, changed took \(changed)s"
        )
    }
}
