import Foundation

/// What a Codex session's own rollout (`~/.codex/sessions/…/rollout-*.jsonl`) says about it: how full
/// its context is, the step a running turn is on, and the agents it spawned that are mid-turn. The session
/// is tied to its rollouts by the files its Codex process holds open, never by folder or start time.
public struct CodexRolloutReader: SessionLiveReader {
    /// How much of the rollout's end is read: the newest token count and the running turn's last
    /// tool call are near it.
    public static let tailBytes = 1 << 20

    public init() {}

    public func sources(of target: LiveSessionTarget) throws -> [String] {
        target.openFiles.filter(Self.isRollout).sorted()
    }

    public func read(_ target: LiveSessionTarget) throws -> SessionLiveDetail {
        var failures: [any Error] = []
        func attempt<T>(_ read: () throws -> T?) -> T? {
            do { return try read() } catch { failures.append(error); return nil }
        }
        let rollouts = target.openFiles.filter(Self.isRollout).map { path in (path: path, meta: attempt { try Self.meta(of: path) }) }
        // An agent Codex spawned has a rollout of its own, newer than the session's. Of the rest the newest
        // counts: rollout names begin with their start time.
        let known = rollouts.filter { $0.meta != nil }
        let own = known.filter({ $0.meta?.parent_thread_id == nil }).max(by: { $0.path < $1.path })
            ?? (known.isEmpty ? rollouts.max { $0.path < $1.path } : nil)
        var detail = SessionLiveDetail()
        if let own {
            detail = attempt { Self.detail(fromLines: try Self.tailLines(of: own.path)) } ?? detail
        }
        // One whose head does not say whose it is may be an agent of this session: its agents are then unknown.
        if let thread = own?.meta?.id, known.count == rollouts.count {
            let children = rollouts.filter { $0.meta?.parent_thread_id == thread }.sorted { $0.path < $1.path }
            detail.subagentRuns = attempt {
                try children.compactMap { child in try child.meta.flatMap { try Self.running($0, at: child.path) } }
            }
        }
        guard failures.isEmpty else { throw PartialLiveRead(detail: detail, failures: failures) }
        return detail
    }

    /// The head of a rollout that says whose it is.
    private struct Meta: Decodable {
        struct Source: Decodable {
            struct Subagent: Decodable { let thread_spawn: Spawn? }
            struct Spawn: Decodable {
                let agent_path: String?
                let agent_nickname: String?
                let agent_role: String?
            }
            let subagent: Subagent?

            /// A session the user started has a word here, not an object.
            init(from decoder: Decoder) throws {
                subagent = try? decoder.container(keyedBy: Key.self).decode(Subagent.self, forKey: .subagent)
            }
            private enum Key: CodingKey { case subagent }
        }
        let id: String?
        let parent_thread_id: String?
        let timestamp: String?
        let source: Source?
    }

    private struct MetaLine: Decodable {
        let type: String?
        let payload: Meta?
    }

    /// The most of a rollout's first line that is read: it holds the session's instructions too.
    private static let headBytes = 1 << 20

    /// The rollout's first line, when it is a session's head; nil when it is not, or is not whole yet.
    private static func meta(of path: String) throws -> Meta? {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var head = Data()
        while head.count < headBytes, let chunk = try handle.read(upToCount: 1 << 16), !chunk.isEmpty {
            if let end = chunk.firstIndex(of: 0x0A) {
                head.append(chunk[..<end])
                guard let line = try? JSONDecoder().decode(MetaLine.self, from: head) else { return nil }
                return line.type == "session_meta" ? line.payload : nil
            }
            head.append(chunk)
        }
        return nil
    }

    /// The spawned agent of the rollout at `path`, or nil when its newest turn has ended.
    private static func running(_ meta: Meta, at path: String) throws -> SessionSubagent? {
        guard let id = meta.id else { return nil }
        let lines = try tailLines(of: path)
        let newest = lines.reversed().lazy.compactMap(turnBoundary).first
        // No boundary in the tail: a turn that has outgrown it.
        guard newest == nil || newest == "task_started" else { return nil }
        let written = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        guard let started = meta.timestamp.flatMap(TranscriptLine.parseTimestamp) ?? written else { return nil }
        let spawn = meta.source?.subagent?.thread_spawn
        let task = spawn?.agent_path.flatMap { $0.split(separator: "/").last.map(String.init) }
        return SessionSubagent(id: id, name: spawn?.agent_nickname, title: task ?? spawn?.agent_nickname ?? "Codex agent",
                               type: spawn?.agent_role, step: detail(fromLines: lines).step, startedAt: started, activeAt: written)
    }

    /// The turn boundary a line is, by its event's name.
    private static func turnBoundary(_ line: String) -> String? {
        guard line.contains("task_") || line.contains("turn_aborted"),
              let decoded = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)), decoded.type == "event_msg",
              let name = decoded.payload?.type, ["task_started", "task_complete", "turn_aborted"].contains(name) else { return nil }
        return name
    }

    static func isRollout(_ path: String) -> Bool {
        path.contains("/.codex/sessions/") && (path as NSString).lastPathComponent.hasPrefix("rollout-")
            && path.hasSuffix(".jsonl")
    }

    /// The last `tailBytes` of the file as lines, the first dropped when the read began mid-line.
    static func tailLines(of path: String) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try handle.seek(toOffset: start)
        let data = try handle.readToEnd() ?? Data()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    private struct Line: Decodable {
        let type: String?
        let payload: Payload?
    }

    private struct Payload: Decodable {
        let type: String?
        let name: String?
        let input: String?
        let arguments: String?
        let info: Info?
    }

    private struct Info: Decodable {
        struct Usage: Decodable { let total_tokens: Int? }
        let last_token_usage: Usage?
        let model_context_window: Int?
    }

    /// The context from the newest token count; the step from the last tool call after the newest
    /// turn start, unless that turn has ended.
    static func detail(fromLines lines: [String]) -> SessionLiveDetail {
        var contextPercent: Int?
        var step: String?
        var stepSeen = false
        for line in lines.reversed() {
            guard let decoded = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)), let payload = decoded.payload else { continue }
            switch (decoded.type, payload.type) {
            case ("event_msg", "token_count"):
                if contextPercent == nil, let used = payload.info?.last_token_usage?.total_tokens,
                   let window = payload.info?.model_context_window, window > 0 {
                    contextPercent = footerPercent(used: used, window: window)
                }
            case ("event_msg", "task_complete"), ("event_msg", "turn_aborted"):
                // The newest turn is over: no tool call before this is a running step.
                stepSeen = true
            case ("event_msg", "task_started"):
                stepSeen = true
            case ("response_item", "custom_tool_call"), ("response_item", "function_call"):
                if !stepSeen {
                    step = label(name: payload.name, input: payload.input, arguments: payload.arguments)
                    stepSeen = true
                }
            default:
                break
            }
            if contextPercent != nil, stepSeen { break }
        }
        return SessionLiveDetail(contextPercent: contextPercent, step: step)
    }

    /// The tokens Codex counts as always in the context: prompts, tools, and room to compact.
    static let baselineTokens = 12_000

    /// How full the context is, as Codex's own footer shows it (codex-rs 0.163.0,
    /// `TokenUsage::percent_of_context_window_remaining`): the baseline comes off both the tokens
    /// used and the window, what is left is rounded, and the figure is 100 less that. A window no
    /// bigger than the baseline leaves nothing.
    static func footerPercent(used: Int, window: Int) -> Int {
        guard window > baselineTokens else { return 100 }
        let effective = Double(window - baselineTokens)
        // Not `used - baselineTokens`: a count near Int.min would overflow it.
        let inUse = used > baselineTokens ? Double(used - baselineTokens) : 0
        // `rounded()` rounds a half away from zero, as Rust's `f64::round` does.
        let left = (max(0, effective - inUse) / effective * 100).rounded()
        return 100 - Int(min(100, max(0, left)))
    }

    /// One line for a tool call, in the style of a Claude session's: a command by its first line, an
    /// edit by its file, a code-mode call by the first tool it calls.
    static func label(name: String?, input: String?, arguments: String?) -> String? {
        guard let name else { return nil }
        let args = arguments.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        switch name {
        case "exec":
            // Code mode: JavaScript that calls Codex's tools.
            guard let code = input else { return nil }
            return codeLabel(code) ?? "Running code"
        case "js":
            if let title = (args["title"] as? String).map(firstLine), !title.isEmpty { return title }
            return "Running code"
        case "exec_command":
            return (args["cmd"] as? String).map { "$ \(firstLine($0))" } ?? name
        case "shell":
            return (args["command"] as? [String]).map { "$ \(firstLine($0.joined(separator: " ")))" } ?? name
        case "apply_patch":
            return patchLabel(input ?? (args["input"] as? String) ?? "") ?? "Editing files"
        default:
            return toolLabel(name)
        }
    }

    /// The first tool a code-mode call uses, labelled as that tool's own call would be.
    static func codeLabel(_ code: String) -> String? {
        guard let call = code.firstMatch(of: /tools\.([A-Za-z0-9_]+)\(/) else { return nil }
        let tool = String(call.1)
        let rest = String(code[call.range.upperBound...])
        switch tool {
        case "exec_command":
            guard let cmd = rest.firstMatch(of: /cmd\s*:\s*"((?:\\.|[^"\\])*)"/) else { return "$ …" }
            return "$ \(firstLine(unescape(String(cmd.1))))"
        case "apply_patch":
            return patchLabel(unescape(rest)) ?? "Editing files"
        case "write_stdin":
            return "Writing to a running command"
        default:
            return toolLabel(tool)
        }
    }

    /// An MCP tool by its own name, any other by its name.
    private static func toolLabel(_ tool: String) -> String {
        tool.hasPrefix("mcp__") ? "Using \(tool.components(separatedBy: "__").last ?? tool)" : tool
    }

    /// The first file a patch touches, by name.
    private static func patchLabel(_ patch: String) -> String? {
        guard let file = patch.firstMatch(of: /\*\*\* (?:Update|Add|Delete) File: ([^\n"\\]+)/) else { return nil }
        let path = String(file.1).trimmingCharacters(in: .whitespaces)
        return "✎ \((path as NSString).lastPathComponent)"
    }

    private static func firstLine(_ text: String) -> String {
        text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// A JavaScript string literal's common escapes, enough to read a command.
    private static func unescape(_ literal: String) -> String {
        literal.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }
}
