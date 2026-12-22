import XCTest
@testable import LinkCKit

/// A Codex process holds its session's rollout open and one for each agent it spawned, which names its parent thread.
final class CodexSubagentTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-codexsub-\(UUID().uuidString)/.codex/sessions/2027/01/15")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private let started = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
    private let completed = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
    private func call(_ cmd: String) -> String {
        #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"\#(cmd)\"}"}}"#
    }
    private func main(_ id: String) -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","source":"cli","timestamp":"2027-01-15T08:00:00.000Z"}}"#
    }
    private func child(_ id: String, of parent: String, path: String = "/root/media_ui") -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","parent_thread_id":"\#(parent)","timestamp":"2027-01-15T08:00:00.000Z","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\#(parent)","depth":1,"agent_path":"\#(path)","agent_nickname":"Turing","agent_role":null}}}}}"#
    }

    private func rollout(_ name: String, _ lines: [String]) throws -> String {
        let url = dir.appendingPathComponent("rollout-\(name).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: url.path)
        return url.path
    }

    private func read(_ files: [String]) throws -> SessionLiveDetail {
        try CodexRolloutReader().read(LiveSessionTarget(sessionId: "S1", agent: .codex, cwd: "/p", openFiles: files))
    }

    /// The newest rollout open is the child's: the session's own step still comes from its own.
    func testTheSessionsStepIsItsOwnAndItsRunningChildIsListed() throws {
        let own = try rollout("1", [main("M"), started, call("make all")])
        let sub = try rollout("2", [child("C", of: "M"), main("M"), started, call("npm test")])
        let detail = try read([own, sub])
        XCTAssertEqual(detail.step, "$ make all")
        XCTAssertEqual(detail.subagentRuns, [
            SessionSubagent(id: "C", name: "Turing", title: "media_ui", type: nil, step: "$ npm test", startedAt: t0, activeAt: t0),
        ])
        XCTAssertEqual(try CodexRolloutReader().sources(of: LiveSessionTarget(sessionId: "S1", agent: .codex, cwd: "/p", openFiles: [sub, own])), [own, sub])
    }

    func testAChildWhoseTurnEndedIsNotRunning() throws {
        let files = [try rollout("1", [main("M"), started]), try rollout("2", [child("C", of: "M"), started, call("ls"), completed])]
        XCTAssertEqual(try read(files).subagentRuns, [])
    }

    /// An agent of another thread, or of a child, is not given to this session.
    func testARolloutWithAnotherParentIsNotListed() throws {
        let files = [try rollout("1", [main("M"), started]), try rollout("2", [child("C", of: "OTHER"), started])]
        XCTAssertEqual(try read(files).subagentRuns, [])
    }

    func testNoRolloutOfItsOwnSaysNothing() throws {
        XCTAssertNil(try read([]).subagentRuns)
        XCTAssertNil(try read([try rollout("2", [child("C", of: "M"), started])]).subagentRuns)
    }

    /// A child whose head is not written yet is not taken for the session, and leaves its subagents unknown.
    func testARolloutWithNoHeadYetIsNotTakenForTheSession() throws {
        for head in [[], [#"{"type":"session_meta","payload":{"id":7}}"#]] {
            let detail = try read([try rollout("1", [main("M"), started, call("make all")]), try rollout("2", head)])
            XCTAssertEqual(detail.step, "$ make all")
            XCTAssertNil(detail.subagentRuns)
        }
    }

    /// A child that can't be read is said, and costs the session nothing but the list of its agents.
    func testAnUnreadableChildKeepsTheSessionsOwnStep() throws {
        let own = try rollout("1", [main("M"), started, call("make all")])
        let gone = dir.appendingPathComponent("rollout-2.jsonl").path
        XCTAssertThrowsError(try read([own, gone])) { error in
            let partial = error as? PartialLiveRead
            XCTAssertEqual(partial?.detail.step, "$ make all")
            XCTAssertNil(partial?.detail.subagentRuns)
        }
    }

    func testAStaleChildIsLeftOutWhenAsked() throws {
        let run = SessionSubagent(id: "C", name: nil, title: "x", type: nil, step: nil, startedAt: t0, activeAt: t0)
        let detail = SessionLiveDetail(subagentRuns: [run])
        XCTAssertEqual(detail.fresh(at: t0.addingTimeInterval(599)).subagentRuns, [run])
        XCTAssertEqual(detail.fresh(at: t0.addingTimeInterval(599)).subagents.map(\.name), ["x"])
        XCTAssertEqual(detail.fresh(at: t0.addingTimeInterval(600)).subagentRuns, [])
        XCTAssertEqual(detail.fresh(at: t0.addingTimeInterval(600)).subagents, [])
        XCTAssertNil(SessionLiveDetail().fresh(at: t0).subagentRuns)
    }
}
