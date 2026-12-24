import Foundation

/// One line of the inspector with an optional meter: a usage window or an agent's figure.
public struct InspectorMeter: Equatable, Sendable, Identifiable {
    /// The widths, in characters, that every line of the block gives its figure and its wait.
    public struct Columns: Equatable, Sendable {
        public let figure: Int
        public let wait: Int

        public init(figure: Int, wait: Int) {
            self.figure = figure
            self.wait = wait
        }
    }

    public var id: String { label }
    public let label: String
    /// The agent and window in full, for VoiceOver: `label` names an agent on its first line only.
    public let name: String
    /// nil draws no meter, only the figure, which then has the row to itself.
    public let percent: Int?
    /// "37%", or "~37%" for a reading that may no longer be true.
    public let figure: String
    public let wait: String?
    public let columns: Columns
    /// The figure's tone when it is not plain secondary text.
    public let tone: TUITone?
    public let help: String

    /// The figure and its wait as one phrase: "37% · 2h".
    public var text: String { wait.map { "\(figure) · \($0)" } ?? figure }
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
    /// What the session is doing now, trimmed, while it works or waits on a permission; else nil.
    public let doing: String?
    public let folder: String
}

/// The inspector's sections, for the selected session or, with none, for every agent. Pure.
public struct InspectorContent: Equatable, Sendable {
    public let header: InspectorHeader?
    /// When the session's prompt cache goes cold, as a short clock text; nil when it has no cache time.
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

    /// The selected session. `cache` is its prompt cache's clock text. `usage` is every agent's rows as the overview has them, and shows with the session's agent first; `cap` a limit
    /// linkC watched happen on that agent in the session's repo, which while it holds is the agent's whole
    /// row, as the overview shows a capped agent. `tasks` are its project's inbox tasks (the open ones it
    /// sent or holds, plus failed or expired ones from the last day); `cards` its repo's agent cards,
    /// `repoProblem` what stopped the column from listing them.
    public static func session(_ facts: SessionFacts, cache: String?, usage: [UsageRow], cap: AgentLimitStatus?,
                               tasks: [TaskRecord], cards: [AgentCard], repoProblem: String?,
                               now: Date) -> InspectorContent {
        let status = TUIGlyph.session(state: facts.state, tone: facts.tone, limited: facts.limited)
        let named = facts.model.flatMap { $0.isEmpty ? nil : AgentCard.modelLabel($0) }
        let header = InspectorHeader(
            status: status, title: facts.title,
            stateText: status == .needsYou ? "needs you" : facts.stateText,
            line: [facts.project, facts.agent.rawValue, named].compactMap { $0 }.joined(separator: " · "),
            doing: ShownActivity(activity: facts.activity, state: facts.state)?.text,
            folder: facts.folder)

        let capRow = cap.flatMap { $0.cooldownExpiresAt > now ? $0 : nil }
            .map { UsageRow(agent: facts.agent, lines: [UsageRows.capLine($0, now: now)]) }
        let agentRow = capRow ?? usage.first { $0.agent == facts.agent }
        let others = usage.filter { $0.agent != facts.agent }
        let meters = Self.meters(of: (agentRow.map { [$0] } ?? []) + others)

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

        return InspectorContent(header: header, cache: cache, usageTitle: "usage", usage: meters,
                                tasksTitle: "tasks \(own.count)", tasks: own, repo: repo,
                                repoProblem: repoProblem)
    }

    /// No session selected: every agent's usage, then the open tasks across projects.
    public static func overview(usage: [UsageRow], tasks: [ProjectTask], now: Date) -> InspectorContent {
        let meters = Self.meters(of: usage)
        let open = tasks.filter { $0.task.state.isOpen }
            .sorted { $0.task.createdAt < $1.task.createdAt }
            .map {
                InspectorTask(id: $0.task.id, status: TUIGlyph.task($0.task.state), title: firstLine($0.task.prompt),
                              detail: "\($0.project) → \($0.task.toAgent.rawValue)", openId: $0.task.assigneeSessionId)
            }
        return InspectorContent(header: nil, cache: nil, usageTitle: "usage", usage: meters,
                                tasksTitle: "tasks \(open.count) open", tasks: open, repo: [],
                                repoProblem: nil)
    }

    /// Each usage line as a meter whose label sets the agent's name on its first line and the window beside
    /// it, in columns as wide as the longest name, window, figure and wait shown.
    private static func meters(of usage: [UsageRow]) -> [InspectorMeter] {
        let nameWidth = usage.map { $0.agent.rawValue.count }.max() ?? 0
        let windowWidth = max(2, usage.flatMap(\.lines).compactMap { $0.window?.count }.max() ?? 0)
        let metered = usage.flatMap(\.lines).filter { $0.percent != nil }
        let columns = InspectorMeter.Columns(figure: metered.map { Self.figure(of: $0).count }.max() ?? 0,
                                             wait: metered.compactMap { $0.wait?.count }.max() ?? 0)
        return usage.flatMap { row in
            row.lines.enumerated().map { index, line in
                let name = index == 0 ? row.agent.rawValue : ""
                return InspectorMeter(
                    label: name.padding(toLength: nameWidth, withPad: " ", startingAt: 0) + " "
                        + (line.window ?? "").padding(toLength: windowWidth, withPad: " ", startingAt: 0),
                    name: [row.agent.rawValue, line.window].compactMap { $0 }.joined(separator: " "),
                    percent: line.percent, figure: Self.figure(of: line), wait: line.wait, columns: columns,
                    tone: line.tone, help: line.help)
            }
        }
    }

    /// The line's figure, marked as about right when its reading is old.
    private static func figure(of line: UsageLine) -> String {
        (line.isStale ? "~" : "") + line.figure
    }

    /// How often the inspector re-reads. What a session is doing comes off a terminal screen nothing
    /// publishes, so a working session on screen is read every second; any other once in 15 s; and one
    /// nobody can see, hourly. `followedState` is the session it follows, nil for the overview.
    public static func refreshInterval(followedState: SessionState?, visible: Bool) -> TimeInterval {
        guard visible else { return 3600 }
        return followedState == .working ? 1 : 15
    }

    /// A prompt's first non-empty line, at most 80 characters.
    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return String(line.prefix(80))
    }
}
