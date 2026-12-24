import CryptoKit
import Foundation

/// What a linkC mod may ask for in its `mod.json`. Naming a permission here only makes the manifest
/// valid: a surface or call a build of linkC does not have yet is simply absent from `$`.
public enum ModPermission: String, CaseIterable, Sendable, Hashable {
    case tab, inspector, sidebar, bar, events, commands, theme, sessions, data, canvas
    case sessionsSend = "sessions:send"
    case sessionsLabel = "sessions:label"
    case fsRead = "fs:read"
    case web
    case open
    case net
    case exec

    /// What the permission lets a mod do, as the trust prompt lists it.
    var capability: String {
        switch self {
        case .tab: return "add a tab"
        case .inspector: return "add an inspector section"
        case .sidebar: return "add a sidebar section"
        case .bar: return "add a line to the top or bottom bar"
        case .events: return "watch agent activity"
        case .commands: return "add commands"
        case .theme: return "restyle linkC"
        case .sessions: return "read your sessions"
        case .sessionsSend: return "send text to your sessions"
        case .sessionsLabel: return "label your sessions in the project tree"
        case .fsRead: return "read files in this repo"
        case .data: return "receive agent data"
        case .canvas: return "add a mod canvas section"
        case .web: return "display a bundled web interface that runs JavaScript"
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

/// One entry of `mod.json`'s `"exec"` list: a program, and the arguments it may be run with.
public struct ModExecRule: Equatable, Hashable, Sendable {
    public let command: String
    /// One rule for each argument: `"*"` matches exactly one argument, a last `"**"` matches every argument
    /// left (none too), and anything else matches that argument exactly. Nil, for an entry written as a bare
    /// string: any arguments.
    public let args: [String]?

    public init(command: String, args: [String]?) {
        self.command = command
        self.args = args
    }

    /// Whether a call with `arguments` matches the rule.
    public func allows(_ arguments: [String]) -> Bool {
        guard let args else { return true }
        var next = 0
        for (index, rule) in args.enumerated() {
            if rule == "**", index == args.count - 1 { return true }
            guard next < arguments.count, rule == "*" || rule == arguments[next] else { return false }
            next += 1
        }
        return next == arguments.count
    }

    /// The arguments as the trust prompt says them: `pr list <one argument>`.
    var said: String {
        guard let args else { return "any arguments" }
        return args.map { rule in
            switch rule {
            case "*": return "<one argument>"
            case "**": return "<any arguments>"
            default:
                guard rule.range(of: #"^[A-Za-z0-9._/:=@%+,-]+\z"#, options: .regularExpression) == nil else { return rule }
                return Self.quoted(rule)
            }
        }.joined(separator: " ")
    }

    /// `text` as a JSON string: in quotes, with `"`, `\` and control characters escaped.
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

/// The program an `exec` command was found at as the mod loaded: its absolute path, and the SHA-256 of its
/// bytes (lowercase hex). The trust answer is about this program: another path, or other bytes at the same
/// path, is asked about again.
public struct ModPinnedProgram: Equatable, Sendable {
    public let path: String
    public let digest: String

    public init(path: String, digest: String) {
        self.path = path
        self.digest = digest
    }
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
    /// What `$.exec` may run (`"exec"` in `mod.json`), in the file's order, each once: a program and the
    /// arguments it may have.
    public let execRules: [ModExecRule]
    /// The programs `$.exec` may run: bare names found on the login shell's `PATH`, or absolute paths, each once.
    public let execCommands: [String]

    public init(
        name: String, version: String, description: String? = nil, permissions: [ModPermission] = [], netHosts: [String] = [],
        execRules: [ModExecRule] = []
    ) {
        self.name = name
        self.version = version
        self.description = description
        self.permissions = permissions
        self.netHosts = netHosts
        self.execRules = execRules
        var commands: [String] = []
        for rule in execRules where !commands.contains(rule.command) { commands.append(rule.command) }
        execCommands = commands
    }

    /// Whether some `exec` entry for `command` allows these arguments.
    public func allowsExec(_ command: String, arguments: [String]) -> Bool {
        execRules.contains { $0.command == command && $0.allows(arguments) }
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
        guard !command.isEmpty, isPrintable(command) else { return false }
        if command.hasPrefix("/") {
            let parts = command.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
        return command != "." && command != ".."
            && command.range(of: #"^[A-Za-z0-9._+-]+\z"#, options: .regularExpression) != nil
    }

    /// Text with no control or format character, line or paragraph separator: what the trust prompt shows is
    /// what it is, with nothing hidden or turned around in it.
    static func isPrintable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate: return false
            default: return true
            }
        }
    }

    /// The most argument rules one `exec` entry may have, and the longest one.
    static let argumentRuleLimit = 64
    static let argumentRuleLength = 1024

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
        let execRules = try execList(object["exec"], permissions: permissions)
        return ModManifest(
            name: name, version: version, description: description, permissions: permissions, netHosts: netHosts, execRules: execRules)
    }

    /// The `"exec"` list: each entry a command (any arguments) or `{ "command", "args" }`. Required with the
    /// permission, refused without it.
    private static func execList(_ value: Any?, permissions: [ModPermission]) throws -> [ModExecRule] {
        func refuse(_ message: String) -> ModFailure { ModFailure(message: message, file: fileName) }
        let needed = #"permission "exec" needs an "exec" list of commands, such as "exec": ["gh"]"#
        guard let value else {
            if permissions.contains(.exec) { throw refuse(needed) }
            return []
        }
        guard let entries = value as? [Any] else { throw refuse(#""exec" must be an array"#) }
        guard permissions.contains(.exec) else { throw refuse(#""exec" lists commands, but "permissions" does not ask for "exec""#) }
        let shape = #"exec entry must be a command string or an object such as { "command": "gh", "args": ["pr", "list", "*"] }"#
        var rules: [ModExecRule] = []
        for entry in entries {
            let command: String
            var args: [String]?
            if let bare = entry as? String {
                command = bare
            } else if let fields = entry as? [String: Any], Set(fields.keys) == ["command", "args"],
                      let named = fields["command"] as? String, let list = fields["args"] as? [Any], list.allSatisfy({ $0 is String }) {
                command = named
                args = list.compactMap { $0 as? String }
            } else {
                throw refuse(shape)
            }
            guard isValidCommand(command) else {
                throw refuse(#"exec command "\#(command)" must be a program name (such as "gh") or an absolute path to one"#)
            }
            if let args {
                guard args.count <= argumentRuleLimit else { throw refuse(#"exec "\#(command)": at most \#(argumentRuleLimit) argument rules"#) }
                guard args.allSatisfy({ isPrintable($0) }) else { throw refuse(#"exec "\#(command)": an argument rule has a control character"#) }
                guard args.allSatisfy({ $0.count <= argumentRuleLength }) else {
                    throw refuse(#"exec "\#(command)": an argument rule is longer than \#(argumentRuleLength) characters"#)
                }
                guard !args.dropLast().contains("**") else { throw refuse(#"exec "\#(command)": "**" may only be the last argument rule"#) }
            }
            let rule = ModExecRule(command: command, args: args)
            if !rules.contains(rule) { rules.append(rule) }
        }
        guard !rules.isEmpty else { throw refuse(needed) }
        guard rules.count <= targetLimit else { throw refuse(#""exec" may list at most \#(targetLimit) entries"#) }
        return rules
    }

    /// A fingerprint of the permission set and the connectors' targets, whatever their order: a mod that asks
    /// for something new is not the mod that was trusted.
    public var permissionsHash: String { permissionsHash(pinning: [:]) }

    /// The fingerprint with the program each `exec` command was found at, path and bytes: a program found
    /// somewhere else, or changed, is not the program that was trusted. A manifest with no targets hashes as it
    /// did before connectors existed, so the answers saved then still hold.
    public func permissionsHash(pinning commands: [String: ModPinnedProgram]) -> String {
        var canonical = permissions.map(\.rawValue).sorted().joined(separator: "\n")
        if !netHosts.isEmpty { canonical += "\nnet:" + netHosts.sorted().joined(separator: ",") }
        if !execRules.isEmpty {
            canonical += "\nexec:" + Self.canonical(execRules.map { rule in
                ModExecRule.quoted(rule.command) + (rule.args.map { ",[" + $0.map(ModExecRule.quoted).joined(separator: ",") + "]" } ?? "")
            })
        }
        if !commands.isEmpty {
            canonical += "\nexec-programs:" + Self.canonical(commands.map { command, program in
                [command, program.path, program.digest].map(ModExecRule.quoted).joined(separator: ",")
            })
        }
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Entries, each written as JSON array items, sorted: the same set is always written the same way, and no
    /// command, path or argument can be read as two.
    static func canonical(_ entries: [String]) -> String {
        "[" + entries.sorted().map { "[\($0)]" }.joined(separator: ",") + "]"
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
                return "reach these hosts over https (port 443): " + netHosts.joined(separator: ", ")
            case .exec:
                return "run these programs: " + execCommands.map { command in
                    let program = commands[command].map { $0 == command ? command : "\(command) (\($0))" } ?? command
                    let rules = execRules.filter { $0.command == command }
                    guard rules.allSatisfy({ $0.args != nil }) else { return "\(program) — any arguments" }
                    return "\(program) only as: " + rules.map(\.said).joined(separator: " | ")
                }.joined(separator: "; ")
            default:
                return permission.capability
            }
        }
        return "It can: " + parts.joined(separator: ", ") + "."
    }
}
