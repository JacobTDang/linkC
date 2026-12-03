import Foundation

/// One line of the inspector with an optional meter: a usage window, an agent's figure, or the context.
public struct InspectorMeter: Equatable, Sendable, Identifiable {
    public var id: String { label }
    public let label: String
    /// nil draws no meter, only the text.
    public let percent: Int?
    public let text: String
    /// The text's tone when it is not plain secondary text.
    public let tone: TUITone?
    public let isStale: Bool
    public let help: String
}

/// A delegated task in the inspector.
public struct InspectorTask: Equatable, Sendable, Identifiable {
    public let id: String
    public let status: TUIStatus
    public let title: String
    /// `→ agy` for a task this session sent, `← claude` for one it holds; `project → agent` in the overview.
    public let detail: String
    /// The session a click goes to: the other side of the task, when there is one.
    public let openId: String?
}

/// Another session of the selected session's repo.
public struct InspectorRepoRow: Equatable, Sendable, Identifiable {
    public let id: String
    public let status: TUIStatus
    public let title: String
    public let detail: String
    public let isSelected: Bool
}

public struct InspectorHeader: Equatable, Sendable {
    public let status: TUIStatus
    public let title: String
    public let stateText: String
    /// `project · agent · model`.
    public let line: String
    /// What the session is doing now, trimmed; nil when it has nothing to say.
    public let doing: String?
    public let folder: String
}

/// The inspector's sections, for the selected session or, with none, for every agent. Pure.
public struct InspectorContent: Equatable, Sendable {
    public let header: InspectorHeader?
    public let context: InspectorMeter?
    public let cache: String?
    public let usageTitle: String
    public let usage: [InspectorMeter]
    public let tasksTitle: String
    public let tasks: [InspectorTask]
    public let repo: [InspectorRepoRow]
    /// Why the repo's sessions can't be listed: git could not tell the repo, or a card's cache time is unreadable.
    public let repoProblem: String?

    /// What the app knows of the selected session.
    public struct SessionFacts: Equatable, Sendable {
        public let id: String
        public let title: String
        public let agent: AgentKind
        public let model: String?
        public let project: String
        public let folder: String
        public let state: SessionState
        public let tone: SessionRowStatus.Tone
        public let limited: Bool
        /// The row's state words ("idle 4m", "working 1m 12s").
        public let stateText: String
        /// What the session is doing: the action line a working or permission-waiting session shows.
        public let activity: String?

        public init(id: String, title: String, agent: AgentKind, model: String?, project: String, folder: String,
                    state: SessionState, tone: SessionRowStatus.Tone, limited: Bool, stateText: String,
                    activity: String?) {
            self.id = id
            self.title = title
            self.agent = agent
            self.model = model
            self.project = project
            self.folder = folder
            self.state = state
            self.tone = tone
            self.limited = limited
            self.stateText = stateText
            self.activity = activity
        }
    }

    /// An open task and the project whose inbox holds it.
    public struct ProjectTask: Equatable, Sendable {
        public let task: TaskRecord
        public let project: String

        public init(task: TaskRecord, project: String) {
            self.task = task
            self.project = project
        }
    }

    /// How long a failed or expired task stays in the selected session's list: a day.
    static let failureWindow: TimeInterval = 86_400

    /// The selected session. `contextFill` is 0–1, clamped; a non-finite fill gives no context. `limits` are
    /// its agent's plan windows; `cap` a limit linkC watched happen; `tasks` its project's inbox tasks (the
    /// open ones it sent or holds, plus failed or expired ones from the last day); `cards` its repo's agent cards,
    /// `repoProblem` what stopped the column from listing them.
    public static func session(_ facts: SessionFacts, contextFill: Double?, cache: String?, limits: [KnownLimit],
                               cap: AgentLimitStatus?, tasks: [TaskRecord], cards: [AgentCard], repoProblem: String?,
                               now: Date) -> InspectorContent {
        let status = TUIGlyph.session(state: facts.state, tone: facts.tone, limited: facts.limited)
        let named = facts.model.flatMap { $0.isEmpty ? nil : AgentCard.modelLabel($0) }
        let header = InspectorHeader(
            status: status, title: facts.title,
            stateText: status == .needsYou ? "needs you" : facts.stateText,
            line: [facts.project, facts.agent.rawValue, named].compactMap { $0 }.joined(separator: " · "),
            doing: Self.doing(facts.activity),
            folder: facts.folder)

        let context = contextFill.flatMap { raw -> InspectorMeter? in
            guard raw.isFinite else {
                LogOnce.shared.say("inspector: the context fill \(raw) of session \(facts.id) is not a number — no context shown")
                return nil
            }
            let fill = min(max(raw, 0), 1)
            let percent = Int((fill * 100).rounded())
            // No label: the `context` header above the meter names it.
            return InspectorMeter(label: "", percent: percent, text: "\(percent)%",
                                  tone: fill > 0.75 ? .working : nil, isStale: false, help: "")
        }

        var usage: [InspectorMeter] = []
        if let cap, cap.cooldownExpiresAt > now {
            usage.append(InspectorMeter(
                label: "", percent: nil,
                text: "⊘ limit · retry \(AgeFormat.compact(from: now, to: cap.cooldownExpiresAt))",
                tone: .working, isStale: false, help: cap.reason))
        }
        usage += limits.map { limit in
            let resets = limit.resets.flatMap { text -> Date? in
                let date = AgentCard.date(text)
                if date == nil {
                    LogOnce.shared.say("inspector: the \(facts.agent.rawValue) \(limit.label) window's reset time \"\(text)\" is unreadable — no wait shown")
                }
                return date
            }
            // A window whose reset has passed has rolled over since it was read: dim it, promise no wait.
            let isStale = resets.map { $0 <= now } ?? false
            let wait = resets.flatMap { $0 > now ? $0 : nil }.map { date -> String in
                let left = date.timeIntervalSince(now)
                return left < 86_400 ? AgeFormat.compact(left) : AgeFormat.longSpan(left)
            }
            return InspectorMeter(
                label: limit.label == "7d" ? "weekly" : limit.label, percent: limit.percent,
                text: "\(limit.percent)%" + (wait.map { " · \($0)" } ?? ""),
                tone: limit.percent >= 70 ? .working : nil, isStale: isStale, help: "")
        }
        if usage.isEmpty {
            usage = [InspectorMeter(label: "", percent: nil, text: "— no usage data", tone: .dim, isStale: false,
                                    help: "\(facts.agent.rawValue) reports no plan windows")]
        }

        let recent = now.addingTimeInterval(-Self.failureWindow)
        let own = tasks.filter { task in
            guard task.assigneeSessionId == facts.id || task.fromSessionId == facts.id else { return false }
            switch task.state {
            case .failed, .expired: return (task.finishedAt ?? task.createdAt) >= recent
            case .done, .cancelled: return false
            default: return task.state.isOpen
            }
        }
            .sorted { $0.createdAt < $1.createdAt }
            .map { task -> InspectorTask in
                let sent = task.fromSessionId == facts.id
                return InspectorTask(id: task.id, status: TUIGlyph.task(task.state), title: firstLine(task.prompt),
                                     detail: sent ? "→ \(task.toAgent.rawValue)" : "← \(task.fromAgent.rawValue)",
                                     openId: sent ? task.assigneeSessionId : task.fromSessionId)
            }

        let repo = cards.map { card in
            InspectorRepoRow(id: card.id, status: TUIGlyph.card(card.look), title: card.title,
                             // A card at work with nothing said yet summarises as "…"; its ● already says so.
                             detail: [card.subtitle, card.summary].filter { !$0.isEmpty && $0 != "…" }
                                 .joined(separator: " · "),
                             isSelected: card.isSelected)
        }

        return InspectorContent(header: header, context: context, cache: cache,
                                usageTitle: "usage · \(facts.agent.rawValue)", usage: usage,
                                tasksTitle: "tasks \(own.count)", tasks: own, repo: repo,
                                repoProblem: repoProblem)
    }

    /// No session selected: every agent's usage, then the open tasks across projects.
    public static func overview(usage: UsageRows.Result, tasks: [ProjectTask], now: Date) -> InspectorContent {
        let meters = usage.rows.map {
            InspectorMeter(label: $0.agent.rawValue, percent: $0.percent, text: limitText($0.text) ?? $0.text,
                           tone: $0.isCoral ? .working : nil, isStale: $0.isStale, help: $0.help)
        } + usage.unknown.map {
            InspectorMeter(label: $0.agent.rawValue, percent: nil, text: "— no usage data", tone: .dim,
                           isStale: false, help: $0.reason)
        }
        let open = tasks.filter { $0.task.state.isOpen }
            .sorted { $0.task.createdAt < $1.task.createdAt }
            .map {
                InspectorTask(id: $0.task.id, status: TUIGlyph.task($0.task.state), title: firstLine($0.task.prompt),
                              detail: "\($0.project) → \($0.task.toAgent.rawValue)", openId: $0.task.assigneeSessionId)
            }
        return InspectorContent(header: nil, context: nil, cache: nil, usageTitle: "usage", usage: meters,
                                tasksTitle: "tasks \(open.count) open", tasks: open, repo: [],
                                repoProblem: nil)
    }

    /// A `UsageRows` limit row's text said as the session view says a cap: `⊘ limit · retry 2h`, or `⊘ limit`
    /// when the row names no time. The time is whatever follows `retry` (a cap linkC watched) or `resets`
    /// (a full window), both of them when the agent can be used again. nil for a row that is no limit.
    static func limitText(_ text: String) -> String? {
        guard text.contains("limit hit") else { return nil }
        let wait = text.components(separatedBy: " · ").dropFirst().lazy.compactMap { part -> String? in
            for lead in ["retry ", "resets "] where part.hasPrefix(lead) { return String(part.dropFirst(lead.count)) }
            return nil
        }.first
        return wait.map { "⊘ limit · retry \($0)" } ?? "⊘ limit"
    }

    /// How often the inspector re-reads. What a session is doing comes off a terminal screen nothing
    /// publishes, so a working session on screen is read every second; any other once in 15 s; and one
    /// nobody can see, hourly. `followedState` is the session it follows, nil for the overview.
    public static func refreshInterval(followedState: SessionState?, visible: Bool) -> TimeInterval {
        guard visible else { return 3600 }
        return followedState == .working ? 1 : 15
    }

    /// An activity line, trimmed; nil when there is none or it is blank.
    static func doing(_ activity: String?) -> String? {
        let text = activity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// A prompt's first non-empty line, at most 80 characters.
    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return String(line.prefix(80))
    }
}
