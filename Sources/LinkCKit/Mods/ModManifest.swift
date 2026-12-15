import CryptoKit
import Foundation

/// What a linkC mod may ask for in its `mod.json`. Naming a permission here only makes the manifest
/// valid: a surface or call a build of linkC does not have yet is simply absent from `$`.
public enum ModPermission: String, CaseIterable, Sendable, Hashable {
    case tab, inspector, sidebar, bar, events, commands, theme, sessions, data, canvas
    case sessionsSend = "sessions:send"
    case sessionsLabel = "sessions:label"
    case fsRead = "fs:read"

    /// What the permission lets a mod do, as the trust prompt lists it.
    var capability: String {
        switch self {
        case .tab: return "add a tab"
        case .inspector: return "add an inspector section"
        case .sidebar: return "add a sidebar section"
        case .bar: return "add a bottom-bar widget"
        case .events: return "watch agent activity"
        case .commands: return "add commands"
        case .theme: return "restyle linkC"
        case .sessions: return "read your sessions"
        case .sessionsSend: return "send text to your sessions"
        case .sessionsLabel: return "label your sessions in the project tree"
        case .fsRead: return "read files in this repo"
        case .data: return "receive agent data"
        case .canvas: return "add a mod canvas section"
        }
    }
}

/// Why a mod could not load, run or be read: the message, and where in the mod it happened. The one
/// error type the mod runtime throws and records, so a toast, the log and Settings > Mods all say the
/// same thing.
public struct ModFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    /// The file, relative to the mod folder, when the failure is in one.
    public let file: String?
    public let line: Int?

    public init(message: String, file: String? = nil, line: Int? = nil) {
        self.message = message
        self.file = file
        self.line = line
    }

    /// `mod progress: <message> (index.ts:12)`: the form every report of a failure takes.
    /// The message and file are often a mod's own words, so each is made one short line first.
    public func described(mod name: String) -> String {
        var text = "mod \(name): \(ModText.line(message, limit: 300))"
        if let file { text += " (\(ModText.line(file, limit: 120))\(line.map { ":\($0)" } ?? ""))" }
        return text
    }

    public var description: String { described(mod: "?") }
}

/// A mod's `mod.json`: who it is and what it asks for.
public struct ModManifest: Equatable, Sendable {
    public static let fileName = "mod.json"

    public let name: String
    public let version: String
    public let description: String?
    /// In the order the file lists them, each once.
    public let permissions: [ModPermission]

    public init(name: String, version: String, description: String? = nil, permissions: [ModPermission] = []) {
        self.name = name
        self.version = version
        self.description = description
        self.permissions = permissions
    }

    /// Lowercase letters, digits and dashes, not starting with a dash.
    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first != "-" else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// What is said of a name that is not valid: in a `mod.json`, and by `linkc mod new`.
    static func invalidNameMessage(_ name: String) -> String {
        #"name "\#(name)" must be lowercase letters, digits and "-", and not start with "-""#
    }

    /// One to three numbers joined by dots, then an optional `-` or `+` suffix of letters, digits, dots and
    /// dashes; at most 32 characters. The version is shown in the trust prompt and in Settings, and a mod
    /// writes it.
    static func isValidVersion(_ version: String) -> Bool {
        version.count <= 32
            && version.range(of: #"^[0-9]+(\.[0-9]+){0,2}([-+][0-9A-Za-z.+-]+)?\z"#, options: .regularExpression) != nil
    }

    /// Reads a `mod.json`. `folderName` is the mod's folder: a mod's name is its folder's, so a name is
    /// unique within its scope without a second rule.
    public static func parse(_ data: Data, folderName: String) throws -> ModManifest {
        func refuse(_ message: String) -> ModFailure { ModFailure(message: message, file: fileName) }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw refuse("not valid JSON: \(error.localizedDescription)")
        }
        guard let object = root as? [String: Any] else { throw refuse("mod.json must be a JSON object") }

        func text(_ key: String) throws -> String {
            guard let value = object[key] else { throw refuse(#"missing "\#(key)""#) }
            guard let string = value as? String else { throw refuse(#""\#(key)" must be a string"#) }
            guard !string.isEmpty else { throw refuse(#""\#(key)" must not be empty"#) }
            return string
        }

        let name = try text("name")
        guard isValidName(name) else { throw refuse(invalidNameMessage(name)) }
        guard name == folderName else { throw refuse(#"name "\#(name)" must match its folder name "\#(folderName)""#) }
        let version = try text("version")
        guard isValidVersion(version) else {
            throw refuse(#""version" must look like 1.2.3 (numbers and dots, then an optional -suffix), at most 32 characters"#)
        }

        var description: String?
        if let value = object["description"] {
            guard let string = value as? String else { throw refuse(#""description" must be a string"#) }
            description = ModText.line(string, limit: 280)
        }

        var permissions: [ModPermission] = []
        if let value = object["permissions"] {
            guard let names = value as? [Any], names.allSatisfy({ $0 is String }) else {
                throw refuse(#""permissions" must be an array of strings"#)
            }
            for case let raw as String in names {
                guard let permission = ModPermission(rawValue: raw) else { throw refuse(#"unknown permission "\#(raw)""#) }
                if !permissions.contains(permission) { permissions.append(permission) }
            }
        }
        return ModManifest(name: name, version: version, description: description, permissions: permissions)
    }

    /// A fingerprint of the permission set, whatever its order: a mod that asks for something new is not
    /// the mod that was trusted.
    public var permissionsHash: String {
        let canonical = permissions.map(\.rawValue).sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// "It can: add a tab, read files in this repo, receive agent data." — the second half of the trust
    /// prompt.
    public var capabilitySummary: String {
        guard !permissions.isEmpty else { return "It asks for no permissions." }
        return "It can: " + permissions.map(\.capability).joined(separator: ", ") + "."
    }
}
