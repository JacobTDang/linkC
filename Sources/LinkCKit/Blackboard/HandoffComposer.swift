import Foundation

/// Composes and atomically writes cross-agent handoff memos: a teammate's or a limit reroute's to
/// `.linkc/HANDOFF.md`, a session handoff's to its own file in `.linkc/handoffs/`.
public struct HandoffComposer: Sendable {
    private static let placeholder = "(None recorded)"

    /// Composes a markdown handoff memo for passing context to another agent session. `context` and
    /// `outputFormat` are what the sender of the task being handed over gave beside its prompt (the goal);
    /// each gets a section under the goal when present, so nothing the sender wrote is lost in the handoff.
    public static func compose(
        workspacePath: String,
        sourceAgent: AgentKind?,
        lastGoal: String?,
        context: String? = nil,
        outputFormat: String? = nil,
        gitSummary: String?,
        recentTerminalOutput: String?,
        timestamp: Date = Date()
    ) -> String {
        let trimmedWorkspace = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedWorkspace = trimmedWorkspace.isEmpty ? placeholder : (trimmedWorkspace as NSString).standardizingPath

        let agentText: String
        if let sourceAgent {
            agentText = "[\(sourceAgent.pillText)] \(sourceAgent.displayName)"
        } else {
            agentText = placeholder
        }

        let isoDate = ISO8601DateFormatter().string(from: timestamp)

        let resolvedGoal: String
        if let lastGoal = lastGoal?.trimmingCharacters(in: .whitespacesAndNewlines), !lastGoal.isEmpty {
            resolvedGoal = lastGoal
        } else {
            resolvedGoal = placeholder
        }

        let sections = [("Context", context), ("Output format", outputFormat)].compactMap { title, text -> String? in
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return "## \(title)\n\(text)\n\n"
        }.joined()

        let resolvedGit: String
        if let gitSummary = gitSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !gitSummary.isEmpty {
            resolvedGit = gitSummary
        } else {
            resolvedGit = placeholder
        }

        let resolvedTerminal: String
        if let recentTerminalOutput = recentTerminalOutput?.trimmingCharacters(in: .whitespacesAndNewlines), !recentTerminalOutput.isEmpty {
            resolvedTerminal = "````\n\(recentTerminalOutput)\n````"
        } else {
            resolvedTerminal = placeholder
        }

        return """
        # Project Handoff Memo

        **Workspace:** \(resolvedWorkspace)
        **Timestamp:** \(isoDate)
        **Source Agent:** \(agentText)

        ## Goal
        \(resolvedGoal)

        \(sections)## Git Status Summary
        \(resolvedGit)

        ## Recent Terminal Output
        \(resolvedTerminal)

        """
    }

    /// Where the memo for a handoff to the session `sessionId` is kept, relative to its workspace: one
    /// file per handoff, so it never replaces another handoff's memo or the teammate memo in `HANDOFF.md`.
    public static func sessionMemoPath(for sessionId: String) -> String {
        ".linkc/handoffs/\(sessionId).md"
    }

    /// Atomically writes content to `<workspacePath>/.linkc/HANDOFF.md`.
    @discardableResult
    public static func writeHandoff(workspacePath: String, content: String) throws -> URL {
        try writeHandoff(workspacePath: workspacePath, content: content, at: ".linkc/HANDOFF.md")
    }

    /// Atomically writes content to `<workspacePath>/<relativePath>`, making its folder if needed.
    @discardableResult
    public static func writeHandoff(workspacePath: String, content: String, at relativePath: String) throws -> URL {
        let wsURL = URL(fileURLWithPath: (workspacePath as NSString).standardizingPath, isDirectory: true)
        let targetURL = wsURL.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = content.data(using: .utf8) else {
            throw LinkCError.server("Failed to encode handoff content as UTF-8")
        }

        try data.write(to: targetURL, options: .atomic)
        return targetURL
    }

    /// Composes and atomically writes handoff memo to `<workspacePath>/.linkc/HANDOFF.md`.
    @discardableResult
    public static func writeHandoffSync(
        workspacePath: String,
        sourceAgent: AgentKind?,
        lastGoal: String?,
        context: String? = nil,
        outputFormat: String? = nil,
        gitSummary: String?,
        recentTerminalOutput: String?,
        timestamp: Date = Date()
    ) throws -> URL {
        let content = compose(
            workspacePath: workspacePath,
            sourceAgent: sourceAgent,
            lastGoal: lastGoal,
            context: context,
            outputFormat: outputFormat,
            gitSummary: gitSummary,
            recentTerminalOutput: recentTerminalOutput,
            timestamp: timestamp
        )
        return try writeHandoff(workspacePath: workspacePath, content: content)
    }
}
