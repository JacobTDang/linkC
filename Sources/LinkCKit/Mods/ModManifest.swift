import CryptoKit
import Foundation

/// What a linkC mod may ask for in its `mod.json`. Naming a permission here only makes the manifest
/// valid: a surface or call a build of linkC does not have yet is simply absent from `$`.
public enum ModPermission: String, CaseIterable, Sendable, Hashable {
    case tab, inspector, sidebar, bar, events, commands, theme, sessions, data, canvas
    case sessionsSend = "sessions:send"
    case sessionsLabel = "sessions:label"
    case fsRead = "fs:read"
    case open
    case net
    case exec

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
        case .open: return "open links, files in this repo and apps"
        case .net: return "reach the network"
        case .exec: return "run programs"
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
    /// The hosts `$.http.fetch` may reach (`"net"` in `mod.json`): exact names, each once.
    public let netHosts: [String]
    /// The programs `$.exec` may run (`"exec"` in `mod.json`): bare names found on the login shell's `PATH`, or
    /// absolute paths, each once.
    public let execCommands: [String]

    public init(
        name: String, version: String, description: String? = nil, permissions: [ModPermission] = [], netHosts: [String] = [],
        execCommands: [String] = []
    ) {
        self.name = name
        self.version = version
        self.description = description
        self.permissions = permissions
        self.netHosts = netHosts
        self.execCommands = execCommands
    }

    /// The most entries one `net` or `exec` list may have.
    static let targetLimit = 32

    /// A host name as DNS writes it, in lowercase: labels of letters, digits and inner dashes, joined by dots.
    static func isValidHost(_ host: String) -> Bool {
        host.count <= 253
            && host.range(of: #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z"#, options: .regularExpression) != nil
    }

    /// A program's name (letters, digits, `.`, `_`, `+`, `-`), or an absolute path written plainly: no `..`,
    /// `.` or empty part, and no trailing `/`.
    static func isValidCommand(_ command: String) -> Bool {
        guard !command.isEmpty, !command.contains("\0") else { return false }
        if command.hasPrefix("/") {
            let parts = command.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
        return command != "." && command != ".."
            && command.range(of: #"^[A-Za-z0-9._+-]+\z"#, options: .regularExpression) != nil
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
        /// A connector's list: required with its permission, refused without it, each entry checked.
        func targets(_ key: String, permission: ModPermission, noun: String, example: String, valid: (String) -> Bool,
                     invalid: (String) -> String) throws -> [String] {
            guard let value = object[key] else {
                if permissions.contains(permission) {
                    throw refuse(#"permission "\#(key)" needs \#(noun == "hosts" ? "a" : "an") "\#(key)" list of \#(noun), such as "\#(key)": ["\#(example)"]"#)
                }
                return []
            }
            guard let entries = value as? [Any], entries.allSatisfy({ $0 is String }) else {
                throw refuse(#""\#(key)" must be an array of strings"#)
            }
            guard permissions.contains(permission) else {
                throw refuse(#""\#(key)" lists \#(noun), but "permissions" does not ask for "\#(key)""#)
            }
            var list: [String] = []
            for case let entry as String in entries {
                guard valid(entry) else { throw refuse(invalid(entry)) }
                if !list.contains(entry) { list.append(entry) }
            }
            guard !list.isEmpty else {
                throw refuse(#"permission "\#(key)" needs \#(noun == "hosts" ? "a" : "an") "\#(key)" list of \#(noun), such as "\#(key)": ["\#(example)"]"#)
            }
            guard list.count <= targetLimit else { throw refuse(#""\#(key)" may list at most \#(targetLimit) \#(noun)"#) }
            return list
        }
        let netHosts = try targets("net", permission: .net, noun: "hosts", example: "api.github.com", valid: isValidHost) {
            #"net host "\#($0)" must be an exact host name in lowercase: no wildcard, scheme, port or path"#
        }
        let execCommands = try targets("exec", permission: .exec, noun: "commands", example: "gh", valid: isValidCommand) {
            #"exec command "\#($0)" must be a program name (such as "gh") or an absolute path to one"#
        }
        return ModManifest(
            name: name, version: version, description: description, permissions: permissions, netHosts: netHosts, execCommands: execCommands)
    }

    /// A fingerprint of the permission set and the connectors' targets, whatever their order: a mod that asks
    /// for something new is not the mod that was trusted.
    public var permissionsHash: String { permissionsHash(pinning: [:]) }

    /// The fingerprint with the absolute path each `exec` command was found at: a program found somewhere
    /// else is not the program that was trusted. A manifest with no targets hashes as it did before
    /// connectors existed, so the answers saved then still hold.
    public func permissionsHash(pinning commands: [String: String]) -> String {
        var canonical = permissions.map(\.rawValue).sorted().joined(separator: "\n")
        if !netHosts.isEmpty { canonical += "\nnet:" + netHosts.sorted().joined(separator: ",") }
        if !execCommands.isEmpty { canonical += "\nexec:" + execCommands.sorted().joined(separator: ",") }
        if !commands.isEmpty {
            canonical += "\nexec-paths:" + commands.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        }
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// "It can: add a tab, read files in this repo, receive agent data." — the second half of the trust
    /// prompt.
    public var capabilitySummary: String { capabilitySummary(pinning: [:]) }

    /// The summary with every host and program listed as it will be reached, a bare command with the path it
    /// was found at: what the owner reads is exactly what the mod may reach.
    public func capabilitySummary(pinning commands: [String: String]) -> String {
        guard !permissions.isEmpty else { return "It asks for no permissions." }
        let parts = permissions.map { permission -> String in
            switch permission {
            case .net:
                return "reach these hosts over https: " + netHosts.joined(separator: ", ")
            case .exec:
                return "run these programs: " + execCommands.map { command in
                    guard let path = commands[command], path != command else { return command }
                    return "\(command) (\(path))"
                }.joined(separator: ", ")
            default:
                return permission.capability
            }
        }
        return "It can: " + parts.joined(separator: ", ") + "."
    }
}
