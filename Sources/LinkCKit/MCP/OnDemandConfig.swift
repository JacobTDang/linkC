import CryptoKit
import Foundation

/// Which of the user's Claude tool servers a session starts on first use, and how one is found again. The
/// user's file is only read, and nothing from a server's environment leaves it: a launch names the server, and
/// `linkc-mcp --on-demand` looks the rest up.
enum OnDemandConfig {
    static let flag = "--on-demand"
    static let configFlag = "--config"

    /// How the user's file starts a server.
    struct Server: Equatable {
        var command: String
        var args: [String]
        var env: [String: String]
    }

    /// Settings Claude applies to a server from outside it, so they stay on the entry it reads.
    private static let carried: Set<String> = ["timeout", "alwaysLoad"]
    private static let known: Set<String> = carried.union(["type", "command", "args", "env"])

    /// The `--mcp-config` text that puts `linkc-mcp --on-demand` in place of each of the user's own stdio
    /// servers, for one launch in `cwd`; nil when there is none to replace. Claude lets an entry given at launch
    /// win over every other of its name, so a name the project defines itself is left out. So is a server whose
    /// entry has something linkC would not start as Claude does: a `${NAME}`, which Claude fills in, or a
    /// setting linkC does not know, and one in `off`, which the session does not get at all.
    static func launchConfig(configFile: URL, cwd: String, binary: String, without off: Set<String>) throws -> String? {
        let top = try object(in: configFile)
        let taken = try projectNames(top, cwd: cwd)
            .union(UserToolServers.own).union(off)
        var servers: [String: Any] = [:]
        for (name, value) in top["mcpServers"] as? [String: Any] ?? [:] where !taken.contains(name) {
            guard let entry = value as? [String: Any], known.isSuperset(of: entry.keys), let server = server(entry),
                  !([server.command] + server.args + server.env.values).contains(where: { $0.contains("${") })
            else { continue }
            var replacement = entry.filter { carried.contains($0.key) }
            replacement["type"] = "stdio"
            replacement["command"] = binary
            replacement["args"] = [flag, name, configFlag, configFile.path]
            servers[name] = replacement
        }
        guard !servers.isEmpty else { return nil }
        let data = try JSONSerialization.data(withJSONObject: ["mcpServers": servers],
                                              options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func server(named name: String, configFile: URL) throws -> Server {
        let servers = try object(in: configFile)["mcpServers"] as? [String: Any]
        guard let entry = servers?[name] as? [String: Any], let server = server(entry) else {
            throw LinkCError.process("\(configFile.path) has no stdio server named \(name)")
        }
        return server
    }

    /// The user's own servers by name; nil for one that is not a program on this Mac.
    static func servers(configFile: URL) throws -> [String: Server?] {
        (try object(in: configFile)["mcpServers"] as? [String: Any] ?? [:]).mapValues { ($0 as? [String: Any]).flatMap(server) }
    }

    private static func server(_ entry: [String: Any]) -> Server? {
        guard (entry["type"] as? String ?? "stdio") == "stdio", let command = entry["command"] as? String,
              let args = (entry["args"] ?? [String]()) as? [String],
              let env = (entry["env"] ?? [String: String]()) as? [String: String] else { return nil }
        return Server(command: command, args: args, env: env)
    }

    static func projectNames(configFile: URL, cwd: String) throws -> Set<String> {
        try projectNames(object(in: configFile), cwd: cwd)
    }

    /// The servers `cwd`'s project defines itself: in the user's file under the project's folder, and in each
    /// `.mcp.json` from `cwd` up.
    private static func projectNames(_ top: [String: Any], cwd: String) throws -> Set<String> {
        var names: Set<String> = []
        var defined: [String: Set<String>] = [:]
        for (path, project) in top["projects"] as? [String: [String: Any]] ?? [:] {
            guard let servers = project["mcpServers"] as? [String: Any], !servers.isEmpty else { continue }
            defined[ProjectPath.canonical(path), default: []].formUnion(servers.keys)
        }
        var folder = URL(fileURLWithPath: ProjectPath.canonical(cwd))
        while true {
            names.formUnion(defined[folder.path] ?? [])
            let file = folder.appendingPathComponent(".mcp.json")
            if FileManager.default.fileExists(atPath: file.path) {
                names.formUnion((try object(in: file)["mcpServers"] as? [String: Any] ?? [:]).keys)
            }
            guard folder.path != "/" else { return names }
            folder.deleteLastPathComponent()
        }
    }

    private static func object(in file: URL) throws -> [String: Any] {
        do {
            guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                throw LinkCError.process("it is not a JSON object")
            }
            return object
        } catch {
            throw LinkCError.process("\(file.path) cannot be read — \(error.localizedDescription)")
        }
    }
}

/// The saved cards of the user's tool servers, one file for each server and folder: a server can name the folder
/// it runs in when it says what it does. A card serves for a day, so an updated server is heard again.
struct ServerCards {
    static let maxAge: TimeInterval = 24 * 60 * 60

    let directory: URL

    static var applicationSupport: ServerCards {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC", isDirectory: true)
            .appendingPathComponent("server-cards", isDirectory: true)
        return ServerCards(directory: dir)
    }

    /// Named by a digest of how the server is started. Of its environment only the names count: the values can
    /// be secrets.
    private func file(_ server: OnDemandConfig.Server, _ cwd: String) throws -> URL {
        let parts = [[server.command], server.args, server.env.keys.sorted(), [cwd]]
        let digest = SHA256.hash(data: try JSONEncoder().encode(parts))
        return directory.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }

    func read(server: OnDemandConfig.Server, cwd: String, now: Date) throws -> ServerCard? {
        let file = try file(server, cwd)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedAt = object["savedAt"] as? Double, let version = object["requestedVersion"] as? String,
              let hello = object["hello"] as? [String: Any], let lists = object["lists"] as? [String: [String: Any]]
        else { throw LinkCError.process("\(file.path) is not a server card") }
        guard now.timeIntervalSince1970 - savedAt < Self.maxAge else { return nil }
        return ServerCard(requestedVersion: version, hello: hello, lists: lists)
    }

    /// Forgets the card; none there is fine.
    func remove(server: OnDemandConfig.Server, cwd: String) throws {
        try Self.remove(file(server, cwd))
    }

    private static func remove(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
            // Another session's server removed it first, or there was none.
        }
    }

    /// Saves `card` and removes the cards too old to serve.
    func write(_ card: ServerCard, server: OnDemandConfig.Server, cwd: String, now: Date) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = try file(server, cwd)
        try JSONSerialization.data(withJSONObject: [
            "savedAt": now.timeIntervalSince1970, "requestedVersion": card.requestedVersion,
            "hello": card.hello, "lists": card.lists,
        ] as [String: Any]).write(to: file, options: .atomic)
        try files.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        for old in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) {
            guard let modified = try old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= Self.maxAge else { continue }
            try Self.remove(old)
        }
    }
}
