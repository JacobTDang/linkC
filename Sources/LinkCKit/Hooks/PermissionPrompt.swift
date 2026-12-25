import Foundation

/// A tool call the CLI is about to ask you about.
public struct PermissionPrompt: Sendable, Equatable {
    public let toolName: String
    /// What the call runs: the command of a shell tool, or the texts an MCP server's tool is given, a line each: it
    /// may be a shell of its own. nil for any other tool.
    public let command: String?
    /// The session's permission mode, when the event names it.
    public let mode: String?

    public init(toolName: String, command: String? = nil, mode: String? = nil) {
        self.toolName = toolName
        self.command = command
        self.mode = mode
    }

    /// Why a prompt is yours to answer even in a project whose prompts are accepted.
    public enum Reason: Sendable, Equatable {
        /// It deletes something. Where every other prompt is skipped, the ones left guard against a removal gone wrong.
        case deletes
        /// A shell command linkC was not given.
        case unreadable
        /// A question or a plan: it wants your answer, not your permission.
        case decision
        /// You asked for a plan, so nothing is to be done yet.
        case planning
    }

    /// The tools that run a shell command, given as `command`.
    static let shellTools: Set<String> = ["Bash", "Monitor", "PowerShell"]
    static func isFromMCPServer(_ toolName: String) -> Bool { toolName.hasPrefix("mcp__") }
    private static let decisions: Set<String> = ["AskUserQuestion", "ExitPlanMode"]
    /// Takes a worktree away with what is in it.
    private static let removers: Set<String> = ["ExitWorktree"]

    /// Nil when linkC may accept the prompt for you.
    public var keepsForUser: Reason? {
        if Self.decisions.contains(toolName) { return .decision }
        if mode == "plan" { return .planning }
        if Self.removers.contains(toolName) { return .deletes }
        if Self.isFromMCPServer(toolName),
           Self.matches(Self.removalVerb, toolName) || Self.matches("(?m)^(\(Self.removalVerb))$", command ?? "") { return .deletes }
        guard let command, !command.isEmpty else { return Self.shellTools.contains(toolName) ? .unreadable : nil }
        let isPowerShell = toolName.range(of: "powershell", options: .caseInsensitive) != nil
        return Self.deletes(command) || isPowerShell && Self.matches(Self.powerShellAlias, command) ? .deletes : nil
    }

    /// Whether all it does that keeps it for you is delete things inside `folders` or a temporary folder, for certain.
    func deletesOnlyInside(_ folders: [String], from cwd: String?) -> Bool {
        guard keepsForUser == .deletes, toolName == "Bash", let command else { return false }
        return SafeRemoval(cwd: cwd, roots: folders).allows(command)
    }

    /// Whether `command` names something that deletes files. It is looked for in the text, not in what a shell would
    /// make of it: a mention inside a string counts too, and costs one question.
    static func deletes(_ command: String) -> Bool {
        // `r''m` and `\rm` are `rm` to a shell, and the `\n` of a `printf` ends a line.
        let bare = command.filter { !"\\'\"".contains($0) }
        let lines = command.replacingOccurrences(of: #"\\[nrt]"#, with: "\n", options: .regularExpression)
        return [command, bare, lines].contains { matches(removal, $0) }
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let removal = [
        #"(?<![\w.-])(rm|rmdir|unlink|shred|srm|rimraf)(?![\w.-])"#,
        // As a script of another language calls it: `fs.rmSync(…)`, `Path(…).unlink()`, `FileUtils.rm_rf`.
        #"\.(rm|rmdir|unlink)(Sync)?\s*\("#,
        #"\b(rmtree|rm_rf|rm_r|rm_f|os\.remove|Remove-Item)\b"#,
        #"\s--?delete\b"#,
        #"\bgit\b[^\n;|&]*\s(clean|worktree\s+remove)\b"#,
    ].joined(separator: "|")
    /// `Remove-Item` under its other names. `del` is also a word of Python, so they count in PowerShell alone.
    private static let powerShellAlias = #"(?<![\w.-])(del|erase|rd|ri)(?![\w.-])"#
    /// In an MCP tool's name, or as the whole of a setting it is given: `mode: "delete"`.
    private static let removalVerb = "delete|remove|trash|erase|purge|destroy|wipe"
}
