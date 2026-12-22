import CryptoKit
import Foundation

/// `$.store`: the JSON values one mod keeps, saved in a file of its own in Application Support. Read
/// once, on first use; every `set` writes the file at once. It belongs to the mod's thread, as the rest of its runtime does.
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

    /// The most one value may take, as JSON.
    public static let keyLimit = 256 * 1024
    /// The most all of one mod's values may take in their file.
    public static let fileLimit = 1024 * 1024

    public func set(_ key: String, _ value: JSONValue) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let valueSize = try encoder.encode(value).count
        guard valueSize <= Self.keyLimit else {
            throw ModFailure(message: #"$.store.set: the value for "\#(key)" is \#(Self.kilobytes(valueSize)) KB, over the \#(Self.keyLimit / 1024) KB limit for one key"#)
        }
        var all = try load()
        all[key] = value
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(all)
        guard data.count <= Self.fileLimit else {
            throw ModFailure(message: "$.store.set: this mod's saved values would be \(Self.kilobytes(data.count)) KB, over the \(Self.fileLimit / 1024) KB limit")
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            throw ModFailure(message: "$.store: could not save to \(file.path): \(error.localizedDescription)")
        }
        values = all
    }

    /// Rounded up, so a value over a limit never reads as the limit.
    private static func kilobytes(_ bytes: Int) -> Int { (bytes + 1023) / 1024 }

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
