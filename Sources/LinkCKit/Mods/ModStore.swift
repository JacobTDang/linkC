import CryptoKit
import Foundation

/// `$.store`: the JSON values one mod keeps, saved in a file of its own in Application Support. Read
/// once, on first use; every `set` writes the file at once.
@MainActor
public final class ModStore {
    private let file: URL
    private var values: [String: JSONValue]?

    public init(file: URL) {
        self.file = file
    }

    /// `<root>/user/<name>.json`, or `<root>/repo-<project hash>/<name>.json`: the same name in two
    /// scopes is two mods.
    public static func file(in root: URL, for mod: ModID) -> URL {
        let folder: String
        switch mod.scope {
        case .user:
            folder = "user"
        case .repo(let project):
            let hash = SHA256.hash(data: Data(project.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            folder = "repo-\(hash)"
        }
        return root.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("\(mod.name).json")
    }

    public func get(_ key: String) throws -> JSONValue? {
        try load()[key]
    }

    public func set(_ key: String, _ value: JSONValue) throws {
        var all = try load()
        all[key] = value
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(all).write(to: file, options: .atomic)
        } catch {
            throw ModFailure(message: "$.store: could not save to \(file.path): \(error.localizedDescription)")
        }
        values = all
    }

    private func load() throws -> [String: JSONValue] {
        if let values { return values }
        guard FileManager.default.fileExists(atPath: file.path) else {
            values = [:]
            return [:]
        }
        do {
            let loaded = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: file))
            values = loaded
            return loaded
        } catch {
            throw ModFailure(message: "$.store: the saved values are unreadable (\(file.path)): \(error.localizedDescription)")
        }
    }
}
