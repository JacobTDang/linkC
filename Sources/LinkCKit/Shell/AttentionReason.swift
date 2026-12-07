import Foundation

/// The plain line that says why a session is on the attention list: what a click on its item shows.
/// Pure: every input is a value.
public enum AttentionReason {
    /// Why a session in `state` wants you, or nil when its state wants nothing. `limit` is the agent's
    /// live usage limit, when it has one; for Claude, `usage` is its status-line reading, which names
    /// the window when one is spent.
    public static func line(agent: AgentKind, state: SessionState, limit: AgentLimitStatus?, usage: AgentUsage?, now: Date) -> String? {
        let name = agent.displayName
        switch state {
        case .waitingPermission:
            return "\(name) is waiting for you to answer a permission prompt."
        case .finished, .waitingIdle:
            return "\(name) finished its turn and is waiting for you."
        case .error:
            guard let limit else { return "\(name) stopped on an error." }
            return "\(name) is rate limited: \(cause(of: limit, agent: agent, usage: usage, now: now)). "
                + "It can retry in \(AgeFormat.compact(from: now, to: limit.cooldownExpiresAt))."
        case .starting, .ready, .working, .ended:
            return nil
        }
    }

    /// Why an agent started in a terminal is listed: it waits on you.
    public static func terminalLine(agent: AgentKind) -> String {
        "\(agent.displayName) is waiting for you in this terminal."
    }

    /// What the limit rests on: Claude's spent window when its status line shows one, else the rule
    /// that matched the agent's screen.
    private static func cause(of limit: AgentLimitStatus, agent: AgentKind, usage: AgentUsage?, now: Date) -> String {
        if agent == .claude, case .atLimit(let window) = ClaudeLimitEvidence.of(usage, now: now),
           let percent = window.usedPercent {
            return "status line at \(Int(percent.rounded()))% of \(window.label)"
        }
        return "it matched '\(limit.reason)'"
    }
}
