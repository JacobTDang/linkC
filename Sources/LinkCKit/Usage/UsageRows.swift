import Foundation

/// One line of an agent's usage: a window's meter, a cap linkC watched, or a failed read.
public struct UsageLine: Equatable, Sendable {
    /// The window as shown: `5h`, `wk`, or another provider's label as it is. nil for a line about
    /// the agent as a whole (a cap, a failed read).
    public let window: String?
    /// The window's figure as a whole percent; 0 for a window that has reset. nil draws no meter.
    public let percent: Int?
    /// What the line says: "37%", "limit", or why there is nothing to say.
    public let figure: String
    /// The wait beside the figure: "2h" to the window's reset, or "reset" once it has. nil when none is known.
    public let wait: String?
    /// The figure's tone when it is not plain secondary text.
    public let tone: TUITone?
    /// The reading may no longer be true: the figure reads as about right (`~49%`) and can never be amber.
    public let isStale: Bool
    /// The hover text. A window says its plan and how old the reading is, or when it reset. A cap
    /// gives its reason, when it was seen, and notes that the retry is linkC's own wait, not the
    /// provider's reset. A failed read gives the reason it failed.
    public let help: String

    public init(window: String?, percent: Int?, figure: String, wait: String?, tone: TUITone?, isStale: Bool, help: String) {
        self.window = window
        self.percent = percent
        self.figure = figure
        self.wait = wait
        self.tone = tone
        self.isStale = isStale
        self.help = help
    }
}

/// One agent's lines in the inspector's usage block.
public struct UsageRow: Equatable, Sendable, Identifiable {
    public var id: AgentKind { agent }
    public let agent: AgentKind
    public let lines: [UsageLine]

    public init(agent: AgentKind, lines: [UsageLine]) {
        self.agent = agent
        self.lines = lines
    }
}

/// Turns what linkC knows about each agent's quota into the inspector's usage block. Pure: every
/// input is a value, and `now` is injected, so every rule below is tested without a clock.
public enum UsageRows {
    /// Fixed, so the section never reshuffles as numbers change.
    public static let order: [AgentKind] = [.claude, .codex, .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .dsh, .agy]

    /// Each enabled agent's row, by the first rule that fits: a cap linkC watched, then a reading's
    /// windows, then a failed read. An agent that matches none has no row, so only agents with
    /// something to show are in the result.
    public static func build(
        claude: AgentUsage?,
        codex: AgentUsage?,
        agy: AgentUsage? = nil,
        dsh: AgentUsage? = nil,
        limits: [AgentKind: AgentLimitStatus],
        isEnabled: (AgentKind) -> Bool = { _ in true },
        now: Date = Date()
    ) -> [UsageRow] {
        var rows: [UsageRow] = []
        for agent in order where isEnabled(agent) {
            // A cap linkC watched happen outranks every other source: it is the hardest fact
            // available, and while it holds the published figures cannot be acted on anyway.
            if let limit = limits[agent], limit.cooldownExpiresAt > now {
                rows.append(UsageRow(agent: agent, lines: [capLine(limit, now: now)]))
                continue
            }

            // Only these agents report anything of their quota; every other agent speaks through its cap alone.
            let usage: AgentUsage?
            switch agent {
            case .claude: usage = claude
            case .codex: usage = codex
            case .agy: usage = agy
            case .dsh: usage = dsh
            case .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .shell: usage = nil
            }
            guard let usage else { continue }

            let isStale = usage.isStale(at: now)
            let readAge = usage.observedAt.map { now.timeIntervalSince($0) }
            // A window with a percentage is a meter; one without has nothing to draw.
            let lines = ordered(usage.windows).compactMap { window -> UsageLine? in
                guard let percent = window.usedPercent else { return nil }
                let used = window.requests.map { count in
                    window.requestLimit.map { "\(count)/\($0) used" } ?? "\(count) used"
                }
                return windowLine(label: window.label, percent: percent, resetsAt: window.resetsAt,
                                  isStale: isStale, readAge: readAge, plan: window.group ?? usage.planType,
                                  used: used, tag: window.group.map(groupTag), now: now)
            }
            if !lines.isEmpty {
                rows.append(UsageRow(agent: agent, lines: lines))
            } else if usage.readFailed {
                rows.append(UsageRow(agent: agent, lines: [failedReadLine(usage)]))
            }
        }
        return rows
    }

    /// One window's line: `0% · reset` once its reset time has passed, else its figure and the wait to
    /// the reset. The one rule for every window the inspector draws. `isStale` says the reading may no longer
    /// be true; `readAge` is how old it is, nil when that is not known, and only the help says it. `used` is
    /// the count the figure came from ("32/1000 used"), for the help; a window that has reset drops it. `tag` is the
    /// short name of the group the window belongs to, when its provider has several: "gemini 5h".
    static func windowLine(
        label: String, percent: Double, resetsAt: Date?, isStale: Bool, readAge: TimeInterval?, plan: String?,
        used: String? = nil, tag: String? = nil, now: Date
    ) -> UsageLine {
        let window = [tag, windowName(label)].compactMap { $0 }.joined(separator: " ")
        // A window that has rolled over no longer holds what was read: it reads empty, whatever the reading's age.
        if let resetsAt, resetsAt <= now {
            return UsageLine(
                window: window, percent: 0, figure: "0%", wait: "reset", tone: nil, isStale: false,
                help: "window reset \(span(now.timeIntervalSince(resetsAt))) ago; nothing read since")
        }

        // Rounded once, so the figure printed and the figure compared against a threshold always
        // agree — a value that displays as "80%" must also be treated as 80, never as 79.6.
        let whole = Int(percent.rounded())
        var help: [String] = []
        if let plan, !plan.isEmpty { help.append(plan) }
        if let used { help.append(used) }
        if let readAge { help.append("read \(span(readAge)) ago") }
        return UsageLine(
            window: window, percent: whole,
            figure: "\(whole)%", wait: resetsAt.map { span($0.timeIntervalSince(now)) },
            tone: !isStale && whole >= Int(AgentUsage.warnThreshold) ? .working : nil,
            isStale: isStale, help: help.joined(separator: " · "))
    }

    /// A quota group's short name beside its windows: its first word in lower case, at most six characters
    /// ("Gemini Models" is `gemini`). A model family's name in a window label is fine; the label stays narrow.
    static func groupTag(_ group: String) -> String {
        String(group.split(whereSeparator: \.isWhitespace).first?.lowercased().prefix(6) ?? "")
    }

    /// The window as the inspector names it: the weekly window is `wk`; any other label stays as it is.
    static func windowName(_ label: String) -> String {
        label == "7d" ? "wk" : label
    }

    /// Group by group in the order read, and in each the 5-hour window first, then the weekly one, then any other in
    /// the order read. Windows of no group are one group.
    private static func ordered(_ windows: [UsageWindow]) -> [UsageWindow] {
        let known = ["5h", "7d"]
        var groups: [String?] = []
        for window in windows where !groups.contains(window.group) { groups.append(window.group) }
        return groups.flatMap { group -> [UsageWindow] in
            let own = windows.filter { $0.group == group }
            return known.flatMap { label in own.filter { $0.label == label } }
                + own.filter { !known.contains($0.label) }
        }
    }

    /// A span as a usage line says it, whether a wait or an age: under a day in seconds, minutes or hours; from
    /// a day on, in days, so a weekly reset never reads "72h". The one place that split is made.
    static func span(_ seconds: TimeInterval) -> String {
        seconds < 86_400 ? AgeFormat.compact(seconds) : AgeFormat.longSpan(seconds)
    }

    private static func failedReadLine(_ usage: AgentUsage) -> UsageLine {
        UsageLine(window: nil, percent: nil, figure: "× can't read usage", wait: nil, tone: .error, isStale: false,
                  help: usage.unavailableReason ?? "no reason given")
    }

    /// A cap reads as a full meter and a red "limit", with its wait beside it.
    static func capLine(_ limit: AgentLimitStatus, now: Date) -> UsageLine {
        // agy limits one quota pool at a time: the hover says which.
        let pool = limit.pool.map { ModelPool.displayName($0) }
        return UsageLine(
            window: nil, percent: 100,
            figure: "limit", wait: span(limit.cooldownExpiresAt.timeIntervalSince(now)),
            tone: .error, isStale: false,
            help: (pool.map { "\($0) pool: " } ?? "")
                + "\(limit.reason) · seen \(span(now.timeIntervalSince(limit.limitedAt))) ago · retry is linkC's own wait, not the provider's reset")
    }
}
