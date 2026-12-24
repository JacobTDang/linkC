import XCTest
@testable import LinkCKit

/// The built `linkc-mcp`, as an agent starts it.
final class MCPServerProcessTests: XCTestCase {
    /// An agent that quits can leave an answer with nobody to read it. The server ends as it does when the agent
    /// closes its input: it takes its folder off linkC's list, and does not crash.
    func testAnAgentThatIsGoneEndsTheServer() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let server = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        server.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("linkc-mcp")
        server.currentDirectoryURL = home
        server.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin"]
        server.standardInput = input
        server.standardOutput = output
        server.standardError = errors
        let ended = expectation(description: "the server ends")
        server.terminationHandler = { _ in ended.fulfill() }
        try server.run()
        defer { if server.isRunning { server.terminate() } }

        // Its input stays open: that nobody reads its answer is all it has to go by.
        try output.fileHandleForReading.close()
        try input.fileHandleForWriting.write(contentsOf: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8) + Data("\n".utf8))
        wait(for: [ended], timeout: 30)

        XCTAssertEqual(server.terminationReason, .exit)
        XCTAssertEqual(server.terminationStatus, 0)
        let registry = home.appendingPathComponent("Library/Application Support/linkC/mcp-workspaces")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: registry.path), [], "its folder is off the list")
    }

    /// A server stood in for with a saved card runs from the first call on, in the agent's folder and with its own
    /// environment, and ends with the agent.
    func testAToolServerOnDemandStartsAtItsFirstCallAndEndsWithTheAgent() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-on-demand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let script = home.appendingPathComponent("sums.sh")
        try """
        #!/bin/sh
        echo "$$" > "$PWD/pid"
        while read -r line; do
          case "$line" in
            *'"initialize"'*) echo '{"jsonrpc":"2.0","id":"linkc-on-demand-initialize","result":{"capabilities":{"tools":{}}}}' ;;
            *'call"'*) echo "{\\"jsonrpc\\":\\"2.0\\",\\"id\\":2,\\"result\\":{\\"said\\":\\"$SUMS_WORD\\"}}" ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let config = home.appendingPathComponent("claude.json")
        let sums = OnDemandConfig.Server(command: script.path, args: [], env: ["SUMS_WORD": "three"])
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["sums": ["command": sums.command, "env": sums.env]]]).write(to: config)
        let cwd = home.resolvingSymlinksInPath().path
        let folder = try XCTUnwrap(realpath(cwd, nil).map { path in defer { free(path) }; return String(cString: path) })
        try ServerCards(directory: home.appendingPathComponent("Library/Application Support/linkC/server-cards"))
            .write(ServerCard(requestedVersion: "1", hello: ["capabilities": ["tools": [String: Any]()]], lists: [:]),
                   server: sums, cwd: folder, now: Date())

        let server = Process(), input = Pipe(), output = Pipe()
        server.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("linkc-mcp")
        server.arguments = ["--on-demand", "sums", "--config", config.path]
        server.currentDirectoryURL = home
        server.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin"]
        server.standardInput = input
        server.standardOutput = output
        let ended = expectation(description: "the stand-in ends")
        server.terminationHandler = { _ in ended.fulfill() }
        try server.run()
        defer { if server.isRunning { server.terminate() } }

        func ask(_ message: String) throws -> String {
            try input.fileHandleForWriting.write(contentsOf: Data((message + "\n").utf8))
            return String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        }
        let pidFile = home.appendingPathComponent("pid")
        XCTAssertTrue(try ask(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1"}}"#).contains("listChanged"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path), "nothing was called yet")
        XCTAssertTrue(try ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{}}"#).contains("three"))
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))

        // Closed from Settings, the server ends, the stand-in stays, and the next call starts it again.
        func copies() -> [ToolServerCopy] {
            ToolServerCopies.read(sessions: [.init(id: "s", pid: getpid(), isAgent: true)], servers: ["sums": sums])
        }
        let copy = try XCTUnwrap(copies().first)
        XCTAssertTrue(copy.isStandIn && copy.isRunning)
        XCTAssertEqual(copy.below.map(\.pid), [pid])
        XCTAssertEqual(ToolServerCopies.stop([copy], timeout: 10), 1)
        // Not `kill(pid, 0)`: it still finds a process that has ended until its parent has collected it.
        XCTAssertFalse(copy.below.contains(where: \.isRunning), "closing stops the real server")
        XCTAssertEqual(copies().map(\.isRunning), [false], "the stand-in stays")
        XCTAssertTrue(try ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{}}"#).contains("three"))
        let next = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertNotEqual(next, pid)
        let nextServer = try XCTUnwrap(RunningProcess(next))

        try input.fileHandleForWriting.close()
        wait(for: [ended], timeout: 30)
        XCTAssertEqual(server.terminationStatus, 0)
        XCTAssertFalse(nextServer.isRunning, "the real server is gone too")
    }
}
