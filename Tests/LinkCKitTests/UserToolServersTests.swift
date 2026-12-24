import XCTest
@testable import LinkCKit

/// The servers Settings > Servers lists, by name only.
final class UserToolServersTests: XCTestCase {
    private var folder: URL!
    private var claude: URL { folder.appendingPathComponent("claude.json") }
    private var codex: URL { folder.appendingPathComponent("config.toml") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-user-servers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testBothCLIsServersAreListedOnceWithoutLinkCsOwn() throws {
        try Data("""
        {"mcpServers":{"sums":{"command":"sums"},"web":{"type":"http","url":"https://example.com"},
        "\(MCPRegistrar.serverName)":{"command":"x"},"\(MCPRegistrar.browserServerName)":{"command":"x"}}}
        """.utf8).write(to: claude)
        try Data("""
        [mcp_servers.sums]
        command = "sums"
        [mcp_servers.sums.env]
        KEY = "hunter2"
        [ mcp_servers."maps" ]
        url = "https://example.com"
        # [mcp_servers.gone]
        [mcp_servers.\(MCPRegistrar.serverName)]
        command = "x"
        [other.mcp_servers]
        """.utf8).write(to: codex)
        XCTAssertEqual(try UserToolServers.list(claude: claude, codex: codex), [
            UserToolServer(name: "maps", isRemote: false, inClaude: false, inCodex: true),
            UserToolServer(name: "sums", isRemote: false, inClaude: true, inCodex: true),
            UserToolServer(name: "web", isRemote: true, inClaude: true, inCodex: false),
        ])
    }

    func testAMissingFileHasNoServersAndABrokenOneIsAnError() throws {
        XCTAssertTrue(try UserToolServers.list(claude: claude, codex: codex).isEmpty)
        try Data("{".utf8).write(to: claude)
        XCTAssertThrowsError(try UserToolServers.list(claude: claude, codex: codex))
    }

    func testCodexIsToldByNameAndNotAboutNamesItsCommandLineCannotHold() throws {
        try Data("[mcp_servers.sums]\n[mcp_servers.\"my.maps\"]\n[mcp_servers.other]\n".utf8).write(to: codex)
        XCTAssertEqual(try UserToolServers.codexArguments(off: ["sums", "my.maps", "gone"], config: codex),
                       ["-c", "mcp_servers.sums.enabled=false"])
    }
}
