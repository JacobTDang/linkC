import XCTest
@testable import LinkCKit

/// Which of the user's servers a process is, by how it was started.
final class ToolServerMatchTests: XCTestCase {
    private func server(_ command: String, _ args: [String] = []) -> OnDemandConfig.Server {
        OnDemandConfig.Server(command: command, args: args, env: [:])
    }

    private func matches(_ server: OnDemandConfig.Server, _ path: String, _ argv: [String]) -> Bool {
        ToolServerCopies.isServer(server, path: path, arguments: argv)
    }

    func testAServerIsFoundByItsCommandAndArguments() {
        XCTAssertTrue(matches(server("sums", ["mcp"]), "/opt/bin/sums", ["/opt/bin/sums", "mcp"]))
        XCTAssertFalse(matches(server("sums", ["mcp"]), "/opt/bin/other", ["/opt/bin/other", "mcp"]))
        XCTAssertFalse(matches(server("sums", ["mcp"]), "/opt/bin/sums", ["/opt/bin/sums", "status"]))
    }

    /// Homebrew's python3 becomes an app bundle's `Python` as it starts.
    func testAnInterpreterThatChangesItsOwnNameIsStillFound() {
        let app = "/opt/Python.framework/Versions/3.14/Resources/Python.app/Contents/MacOS/Python"
        XCTAssertTrue(matches(server("/opt/homebrew/bin/python3", ["/x/server.py"]), app, [app, "/x/server.py"]))
        XCTAssertFalse(matches(server("/opt/homebrew/bin/python3", ["/x/server.py"]), app, [app, "/x/another.py"]))
    }

    func testAScriptRunByItsInterpreterIsFound() {
        XCTAssertTrue(matches(server("/x/run-sums"), "/bin/bash", ["bash", "/x/run-sums"]))
    }

    /// `npx` and `uvx` hand over to `npm exec` and `uv tool uvx`; npm writes its whole title into the first argument.
    func testPackageRunnersAreFound() {
        XCTAssertTrue(matches(server("npx", ["-y", "sums-mcp@1.2"]), "/opt/node", ["npm exec sums-mcp@1.2", "", ""]))
        XCTAssertFalse(matches(server("npx", ["-y", "sums-mcp@1.2"]), "/opt/node", ["npm exec other@1.0", "", ""]))
        XCTAssertTrue(matches(server("uvx", ["sums", "serve"]), "/opt/uv", ["/opt/uv", "tool", "uvx", "sums", "serve"]))
    }

    func testAStandInNamesItsServer() {
        XCTAssertEqual(ToolServerCopies.standInName(["/x/linkc-mcp", "--on-demand", "sums", "--config", "/c"]), "sums")
        XCTAssertNil(ToolServerCopies.standInName(["/x/linkc-mcp", "--browser"]))
        XCTAssertNil(ToolServerCopies.standInName(["/x/other", "--on-demand", "sums"]))
    }
}

/// Real processes: a stand-in for an agent that started two servers of its own.
final class ToolServerCopiesTests: XCTestCase {
    private var folder: URL!
    private var agents: [Process] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-copies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "#!/bin/sh\nwhile read -r l; do :; done\n".write(to: script("sums"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\ntrap '' TERM\n: > \"$0.ready\"\nwhile :; do sleep 0.2; done\n".write(to: script("stubborn"), atomically: true, encoding: .utf8)
        for name in ["sums", "stubborn"] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script(name).path)
        }
    }

    override func tearDownWithError() throws {
        for agent in agents {
            for pid in ProcessSnooper.childPids(of: agent.processIdentifier) { kill(pid, SIGKILL) }
            kill(agent.processIdentifier, SIGKILL)
        }
        try FileManager.default.removeItem(at: folder)
    }

    private func script(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private var servers: [String: OnDemandConfig.Server] {
        ["sums", "stubborn"].reduce(into: [:]) { $0[$1] = OnDemandConfig.Server(command: script($1).path, args: ["-v"], env: [:]) }
    }

    /// An agent that starts `names` and waits.
    private func startAgent(_ names: [String]) throws -> pid_t {
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sh")
        let starts = names.map { "sleep 600 | '\(script($0).path)' -v &" }.joined(separator: "\n")
        agent.arguments = ["-c", starts + "\nwait"]
        try agent.run()
        agents.append(agent)
        return agent.processIdentifier
    }

    private func copies(_ pids: [pid_t], count: Int) throws -> [ToolServerCopy] {
        let deadline = Date().addingTimeInterval(10)
        while true {
            let found = ToolServerCopies.read(sessions: pids.map { .init(id: "\($0)", pid: $0, isAgent: true) }, servers: servers)
            if found.count == count || Date() > deadline { return found }
            usleep(50_000)
        }
    }

    func testEachSessionsCopiesAreFoundWithTheirMemory() throws {
        let found = try copies([startAgent(["sums"]), startAgent(["sums", "stubborn"])], count: 3)
        XCTAssertEqual(found.map(\.name).sorted(), ["stubborn", "sums", "sums"])
        XCTAssertTrue(found.allSatisfy { $0.memory > 0 && $0.isRunning && !$0.isStandIn })
        XCTAssertEqual(Set(found.map(\.sessionId)).count, 2)
    }

    /// The same program started by anything else is not linkC's to stop.
    func testAServerOutsideTheSessionsIsNotFound() throws {
        let agent = try startAgent(["sums"])
        XCTAssertEqual(try copies([agent], count: 1).count, 1)
        XCTAssertTrue(ToolServerCopies.read(sessions: [], servers: servers).isEmpty)
    }

    func testClosingStopsTheCopyAndNothingElse() throws {
        let agent = try startAgent(["sums", "stubborn"])
        let found = try copies([agent], count: 2)
        let sums = try XCTUnwrap(found.first { $0.name == "sums" })
        XCTAssertEqual(ToolServerCopies.stop([sums], timeout: 5), 1)
        XCTAssertEqual(try copies([agent], count: 1).map(\.name), ["stubborn"])
        XCTAssertEqual(kill(agent, 0), 0, "the agent goes on")
    }

    func testACopyThatDoesNotStopIsNotCountedAsStopped() throws {
        let agent = try startAgent(["stubborn"])
        let ready = script("stubborn.ready").path, deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: ready), Date() < deadline { usleep(20_000) }
        let found = try copies([agent], count: 1)
        XCTAssertEqual(ToolServerCopies.stop(found, timeout: 0.5), 0)
    }

    /// The number can belong to another process by the time the user presses close.
    func testAProcessThatIsNoLongerTheSameOneIsLeftAlone() throws {
        let agent = try startAgent(["sums"])
        var copy = try XCTUnwrap(copies([agent], count: 1).first)
        copy.process.started = .init(seconds: 1, microseconds: 0)
        XCTAssertEqual(ToolServerCopies.stop([copy], timeout: 1), 1, "the copy the user saw is gone")
        XCTAssertEqual(try copies([agent], count: 1).count, 1, "and the process with its number was not touched")
    }
}

/// Whether a session waits for a server's answer right now, from its transcript.
final class OpenToolCallsTests: XCTestCase {
    private func use(_ id: String, _ name: String, at: String = "2026-12-23T10:00:00.000Z") -> String {
        #"{"type":"assistant","timestamp":"\#(at)","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":{}}]}}"#
    }

    private func result(_ id: String) -> String {
        #"{"type":"user","timestamp":"2026-12-23T10:00:05.000Z","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"ok"}]}}"#
    }

    private let start = Date(timeIntervalSince1970: 0)

    func testACallWithNoResultIsOpen() {
        let lines = [use("1", "mcp__sums__add"), result("1"), use("2", "mcp__sums__add"), use("3", "mcp__other__add"), use("4", "Bash")]
        XCTAssertEqual(OpenToolCalls.count(of: "sums", in: lines, since: start), 1)
        XCTAssertEqual(OpenToolCalls.count(of: "sum", in: lines, since: start), 0)
    }

    /// Characters a tool's name cannot hold become underscores.
    func testAServersNameIsReadAsToolNamesHaveIt() {
        XCTAssertEqual(OpenToolCalls.count(of: "my.sums", in: [use("1", "mcp__my_sums__add")], since: start), 1)
    }

    /// A conversation resumed after a crash can hold a call nobody answered.
    func testACallFromBeforeTheServerStartedIsNotOnIt() throws {
        let later = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-23T11:00:00Z"))
        XCTAssertEqual(OpenToolCalls.count(of: "sums", in: [use("1", "mcp__sums__add")], since: later), 0)
    }

    func testTheSubagentsTranscriptsCountToo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-open-calls-\(UUID().uuidString)")
        let subagents = folder.appendingPathComponent("talk/subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let main = folder.appendingPathComponent("talk.jsonl")
        try (use("1", "mcp__sums__add") + "\n" + result("1") + "\n").write(to: main, atomically: true, encoding: .utf8)
        XCTAssertEqual(try OpenToolCalls.count(of: "sums", transcript: main.path, since: start), 0)
        try (use("2", "mcp__sums__add") + "\n").write(to: subagents.appendingPathComponent("agent-a.jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try OpenToolCalls.count(of: "sums", transcript: main.path, since: start), 1)
        XCTAssertThrowsError(try OpenToolCalls.count(of: "sums", transcript: folder.path + "/gone.jsonl", since: start))
    }
}
