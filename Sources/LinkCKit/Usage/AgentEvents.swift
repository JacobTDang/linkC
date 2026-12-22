import Foundation

/// One subagent lifecycle event lifted from a transcript line.
public enum AgentEvent: Equatable, Sendable {
    case spawned(toolUseId: String, description: String, type: String?, at: Date)
    /// The spawn made a named teammate: `agentId` names its own transcript. It has not finished.
    case teammateLaunched(toolUseId: String, agentId: String, name: String?)
    case completed(toolUseId: String, resultText: String?, at: Date)
}

/// A subagent's run, assembled from its spawn and (eventually) its completion.
public struct AgentRun: Equatable, Sendable, Identifiable {
    public let id: String            // the spawning tool_use id
    public let description: String   // the agent's own short description
    public let type: String?         // Explore / Plan / general-purpose / …
    public let startedAt: Date
    public var endedAt: Date?
    public var resultText: String?
    /// True when the turn-over backstop ended this run rather than a real completion.
    public var endedBySweep: Bool = false
    /// Set for a named teammate, which outlives the parent's turns: `endedAt` is then the end of its own last
    /// turn, and it is cleared when the teammate works again.
    public var teammateAgentId: String?
    /// The name a teammate goes by.
    public var name: String?

    public var isRunning: Bool { endedAt == nil }

    /// This run as one line of the subagents menu: `runningGlyph` (linkC's working glyph, unless the caller
    /// draws its own) while it runs, its type and description (or "subagent" when it has neither), and its
    /// age, up to `now` while it runs.
    public func menuTitle(now: Date = Date(), runningGlyph: String = TUIStatus.working.glyph) -> String {
        let name = [type, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let marker = isRunning ? runningGlyph + " " : ""
        return marker + (name.isEmpty ? "subagent" : name) + " · " + AgeFormat.compact(from: startedAt, to: endedAt ?? now)
    }
}

/// Parses subagent activity out of session-transcript lines (decoded via the shared
/// `TranscriptLine`). Spawns are `Agent`/`Task` tool_use blocks (their input carries
/// description + subagent_type). Completion differs by agent style: sync agents complete
/// via a real tool_result; async agents' immediate tool_result is only launch metadata —
/// their completion arrives later as a task-notification naming the original tool-use id.
public enum AgentEvents {
    private static let asyncLaunchMarker = "Async agent launched"
    private static let teammateLaunchMarker = "Spawned successfully"
    private static let recognizedSubagentTools: Set<String> = [
        "Agent", "Task", "invoke_subagent", "subagent", "linkc_delegate_task"
    ]

    public static func parse(line: String) -> [AgentEvent] {
        guard let decoded = TranscriptLine.decode(line) else { return [] }
        return events(from: decoded)
    }

    /// The pre-decoded path — `UsageTracker` decodes each line once and feeds every
    /// consumer the same `TranscriptLine`.
    static func events(from decoded: TranscriptLine) -> [AgentEvent] {
        guard let timestamp = decoded.timestamp else { return [] }

        var events: [AgentEvent] = []
        switch decoded.content {
        case .blocks(let blocks):
            for block in blocks {
                if block.type == "tool_use",
                   let name = block.name,
                   recognizedSubagentTools.contains(name),
                   let id = block.id {
                    let description = block.input?.effectiveDescription ?? "Subagent \(name)"
                    events.append(.spawned(
                        toolUseId: id, description: description,
                        type: block.input?.subagentType, at: timestamp
                    ))
                }
                if block.type == "tool_result", let id = block.toolUseId {
                    let text = block.resultText ?? ""
                    // Async agents' immediate tool_result is launch metadata, not a completion.
                    guard !text.hasPrefix(asyncLaunchMarker) else { continue }
                    // So is a teammate's, when it names the teammate.
                    if text.hasPrefix(teammateLaunchMarker), let agentId = field("agent_id", in: text) {
                        events.append(.teammateLaunched(toolUseId: id, agentId: agentId, name: field("name", in: text)))
                        continue
                    }
                    // An empty result still completes the run — dropping it strands the run.
                    events.append(.completed(
                        toolUseId: id, resultText: text.isEmpty ? nil : text, at: timestamp
                    ))
                }
                if block.type == "text", let text = block.text {
                    events.append(contentsOf: notificationCompletions(in: text, at: timestamp))
                }
            }
        case .text(let text):
            events.append(contentsOf: notificationCompletions(in: text, at: timestamp))
        }
        return events
    }

    /// Task-notification bodies carry `<tool-use-id>` and (usually) `<result>` tags.
    private static func notificationCompletions(in text: String, at timestamp: Date) -> [AgentEvent] {
        guard text.contains("<task-notification>"),
              let id = tagged("tool-use-id", in: text) else { return [] }
        return [.completed(toolUseId: id, resultText: tagged("result", in: text), at: timestamp)]
    }

    /// The value of a `key: value` line.
    private static func field(_ key: String, in text: String) -> String? {
        text.split(whereSeparator: \.isNewline).first { $0.hasPrefix("\(key): ") }
            .map { $0.dropFirst(key.count + 2).trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func tagged(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let value = String(text[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// Pairs spawns with completions across incremental feeds. Completions for unknown ids are
/// quiet no-ops (the spawn may predate the tail window).
public struct AgentAssembler: Equatable, Sendable {
    public private(set) var runs: [AgentRun] = []

    public init() {}

    public mutating func feed(_ events: [AgentEvent]) {
        for event in events {
            switch event {
            case .spawned(let id, let description, let type, let at):
                guard !runs.contains(where: { $0.id == id }) else { continue }
                runs.append(AgentRun(id: id, description: description, type: type,
                                     startedAt: at, endedAt: nil, resultText: nil))
            case .teammateLaunched(let id, let agentId, let name):
                guard let index = runs.firstIndex(where: { $0.id == id }) else { continue }
                runs[index].teammateAgentId = agentId
                runs[index].name = name
            case .completed(let id, let resultText, let at):
                guard let index = runs.firstIndex(where: { $0.id == id }) else { continue }
                // A real completion outranks the sweep's guess — take its timestamp so the
                // run surfaces in the recent-completion window. The first real end is kept.
                if runs[index].endedAt == nil || runs[index].endedBySweep {
                    runs[index].endedAt = at
                    runs[index].endedBySweep = false
                }
                if runs[index].resultText == nil { runs[index].resultText = resultText }
            }
        }
        // Bound memory on marathon sessions: past 30 runs the oldest finished ones go. A run still going stays, and
        // so does a teammate, which can work again.
        var surplus = runs.count - 30
        if surplus > 0 {
            runs.removeAll { run in
                guard surplus > 0, run.endedAt != nil, run.teammateAgentId == nil else { return false }
                surplus -= 1
                return true
            }
        }
    }

    /// Turn-over backstop: the transcript never closed these runs out — end them now, so a
    /// lost completion can't show a subagent as running forever. A teammate is not bound to the
    /// parent's turns, so it is left alone.
    public mutating func endAllRunning(at date: Date) {
        for index in runs.indices where runs[index].endedAt == nil && runs[index].teammateAgentId == nil {
            runs[index].endedAt = date
            runs[index].endedBySweep = true
        }
    }

    /// What a teammate's own transcript says of its turn.
    mutating func setTurn(_ turn: TeammateTurn, ofTeammate id: String) {
        guard let index = runs.firstIndex(where: { $0.id == id && $0.teammateAgentId != nil }) else { return }
        switch turn {
        case .active: runs[index].endedAt = nil
        case .ended(let at): runs[index].endedAt = at
        }
    }

    /// A swept run whose own transcript was written after the sweep was not over: it runs again.
    mutating func reopenIfWritten(_ id: String, at written: Date) {
        guard let index = runs.firstIndex(where: { $0.id == id && $0.endedBySweep }),
              let swept = runs[index].endedAt, written > swept else { return }
        runs[index].endedAt = nil
        runs[index].endedBySweep = false
    }
}
