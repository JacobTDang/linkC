import Foundation

/// One of the user's tool servers, as Settings lists it: its name and where it is set up. How it starts, and its
/// environment, stay in the user's file.
public struct UserToolServer: Equatable, Sendable, Identifiable {
    public let name: String
    /// Reached over the network: nothing of it runs on this Mac.
    public let isRemote: Bool
    public let inClaude: Bool
    public let inCodex: Bool

    public var id: String { name }

    init(name: String, isRemote: Bool, inClaude: Bool = true, inCodex: Bool = false) {
        self.name = name
        self.isRemote = isRemote
        self.inClaude = inClaude
        self.inCodex = inCodex
    }
}

/// The servers the user set up for every project, in Claude's and in Codex's own file. Both are only read.
enum UserToolServers {
    /// linkC's own, which sessions need to work with it.
    static let own: Set<String> = [MCPRegistrar.serverName, MCPRegistrar.browserServerName]

    static func list(claude: URL, codex: URL) throws -> [UserToolServer] {
        let inClaude = try exists(claude) ? OnDemandConfig.servers(configFile: claude) : [:]
        let inCodex = try codexNames(codex)
        return Set(inClaude.keys).union(inCodex).subtracting(own).sorted().map { name in
            UserToolServer(name: name, isRemote: inClaude.keys.contains(name) && inClaude[name] == .some(nil),
                           inClaude: inClaude.keys.contains(name), inCodex: inCodex.contains(name))
        }
    }

    /// What tells a Codex launch to leave out the servers in `off`. Codex refuses to start when told about a server
    /// its config does not have, so only those it has are named.
    static func codexArguments(off: Set<String>, config: URL) throws -> [String] {
        guard !off.isEmpty else { return [] }
        return try codexNames(config).intersection(off).subtracting(own).sorted()
            .flatMap { ["-c", "mcp_servers.\($0).enabled=false"] }
    }

    /// The names with a `[mcp_servers.<name>]` table. A name Codex's command line cannot hold, such as one with a
    /// dot, is left out: linkC could not switch it off.
    private static func codexNames(_ config: URL) throws -> Set<String> {
        guard exists(config) else { return [] }
        let header = /^\s*\[\s*mcp_servers\s*\.\s*(?:"([A-Za-z0-9_-]+)"|([A-Za-z0-9_-]+))\s*[.\]]/
        return Set(try String(contentsOf: config, encoding: .utf8).split(whereSeparator: \.isNewline).compactMap { line in
            line.firstMatch(of: header).flatMap { $0.1 ?? $0.2 }.map(String.init)
        })
    }

    private static func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
}
