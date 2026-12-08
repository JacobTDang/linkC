import Foundation

/// What agy, dsh and OpenCode last said of their own usage, and which of them linkC is waiting on. Pure: whether
/// an agent is turned on is passed in, so what happens to a reading when an agent is switched, or when an answer
/// lands after it was, is tested without the app.
public struct AskedUsage: Equatable, Sendable {
    private var readings: [AgentKind: AgentUsage] = [:]
    private var asking: Set<AgentKind> = []

    public init() {}

    /// The agent's last reading, nil when it has none or is turned off.
    public subscript(agent: AgentKind) -> AgentUsage? { readings[agent] }

    /// Whether to ask `agent` now. An agent that is turned off is not asked, and loses its reading; one already
    /// being asked is not asked again, so a slow answer is never waited on twice.
    public mutating func startAsking(_ agent: AgentKind, isEnabled: Bool) -> Bool {
        guard isEnabled else {
            readings[agent] = nil
            return false
        }
        return asking.insert(agent).inserted
    }

    /// `agent`'s answer has landed. It is kept only if the agent is still on: one turned off while the answer was
    /// on its way has nothing to show.
    public mutating func answered(_ agent: AgentKind, with usage: AgentUsage, isEnabled: Bool) {
        asking.remove(agent)
        readings[agent] = isEnabled ? usage : nil
    }

    /// `agent` was turned on or off in Settings. Turned off, its reading goes at once.
    public mutating func switched(_ agent: AgentKind, isEnabled: Bool) {
        if !isEnabled { readings[agent] = nil }
    }
}
