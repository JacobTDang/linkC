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
}
