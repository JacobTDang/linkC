import Foundation

/// A tool call the CLI is about to ask you about.
public struct PermissionPrompt: Sendable, Equatable {
    public let toolName: String
    /// The command of a shell tool; nil for any other tool.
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
        /// It deletes files. Where every other prompt is skipped, the ones left guard against a removal gone wrong.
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
    private static let decisions: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    /// Nil when linkC may accept the prompt for you.
    public var keepsForUser: Reason? {
        if Self.decisions.contains(toolName) { return .decision }
        if mode == "plan" { return .planning }
        guard Self.shellTools.contains(toolName) else { return nil }
        guard let command, !command.isEmpty else { return .unreadable }
        return Self.deletes(command) ? .deletes : nil
    }

    /// Whether `command` names something that deletes, as a word of its own. It is looked for in the text, not in
    /// what a shell would make of it: a mention inside a string counts too, and costs one question.
    private static func deletes(_ command: String) -> Bool {
        // `r''m` and `\rm` are `rm` to a shell.
        let bare = command.filter { !"\\'\"".contains($0) }
        return [command, bare].contains { $0.range(of: removal, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    private static let removal = [
        #"(?<![\w.-])(rm|rmdir|unlink|shred|rimraf)(?![\w.-])"#,
        #"\brmtree\b"#,
        #"\bRemove-Item\b"#,
        #"\s-delete\b"#,
        #"\bgit(\s+-\S+(\s+[^-\s]\S*)?)*\s+clean\b"#,
    ].joined(separator: "|")
}
