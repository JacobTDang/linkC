import Foundation
import LinkCKit

let args = CommandLine.arguments

if args.contains("--install") || args.contains("install") {
    let binaryPath = args.count > 2 ? args[2] : MCPRegistrar.defaultBinaryPath()
    do {
        try MCPRegistrar.registerAll(binaryPath: binaryPath)
        FileHandle.standardError.write(Data("✓ linkc-multiplier and linkc-browser MCP registered across Claude, Cursor, Codex, Antigravity, OpenCode, Freebuff, and Kilo\n".utf8))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Error registering MCP server: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

if args.contains("--help") || args.contains("-h") {
    let help = """
    linkc-mcp — Universal Multi-Agent Shared Context MCP Server

    Usage:
      linkc-mcp            Run stdio MCP server for current working directory
      linkc-mcp --browser  Run the linkc-browser server: the browser linkC runs for this repository
      linkc-mcp --on-demand <name> --config <file>
                           Stand in for the tool server <name> of Claude's <file>, and start it on first use
      linkc-mcp --install  Register server with Claude, Cursor, Codex, Antigravity, OpenCode, Freebuff, and Kilo

    """
    FileHandle.standardError.write(Data(help.utf8))
    exit(0)
}

let cwd = FileManager.default.currentDirectoryPath

if let helper = OnDemandServerRun.request(in: args) {
    exit(OnDemandServerRun.run(name: helper.name, configFile: helper.configFile, cwd: cwd,
                               environment: ProcessInfo.processInfo.environment))
}

if args.contains("--browser") {
    exit(BrowserMCPServer.run(cwd: cwd, environment: ProcessInfo.processInfo.environment))
}

let server = MCPServer(workspaceRoot: cwd)
// linkC serves this folder while this server runs, even when no linkC session works in it: an agent
// started by hand (in a shell, or in another terminal app) can queue tasks here too.
let registry = MCPWorkspaceRegistry.applicationSupport
do {
    try registry.registerCurrentProcess(workspace: cwd)
} catch {
    FileHandle.standardError.write(Data("linkc-mcp: could not register \(cwd) with linkC, so linkC serves tasks queued here only while it has a session in this folder — \(error)\n".utf8))
}

// MCP stdio server loop: reads lines or Content-Length headers from stdin
let stdin = FileHandle.standardInput
let stdout = FileHandle.standardOutput
// Writing to an agent that is gone fails, instead of ending the server where it stands.
signal(SIGPIPE, SIG_IGN)

var readBuffer = Data()

serving: while true {
    let chunk = stdin.availableData
    if chunk.isEmpty {
        break // EOF reached
    }
    readBuffer.append(chunk)

    while let newlineRange = readBuffer.range(of: Data([0x0A])) { // '\n'
        let lineData = readBuffer.subdata(in: 0..<newlineRange.lowerBound)
        readBuffer.removeSubrange(0..<newlineRange.upperBound)

        // Ignore empty lines
        if lineData.isEmpty {
            continue
        }

        // Skip HTTP-style header frames if present
        if let lineStr = String(data: lineData, encoding: .utf8),
           lineStr.lowercased().hasPrefix("content-length:") {
            continue
        }

        // Process line as JSON message
        if let responseData = server.handleMessage(lineData) {
            do {
                try stdout.write(contentsOf: responseData + Data([0x0A])) // \n
            } catch {
                // Nobody reads the answers any more, so there is nobody to serve. Its stderr may be gone too.
                try? FileHandle.standardError.write(contentsOf: Data("linkc-mcp: could not answer — \(error)\n".utf8))
                break serving
            }
        }
    }
}

do {
    try registry.unregister(pid: getpid())
} catch {
    FileHandle.standardError.write(Data("linkc-mcp: could not unregister \(cwd) from linkC — \(error)\n".utf8))
}
