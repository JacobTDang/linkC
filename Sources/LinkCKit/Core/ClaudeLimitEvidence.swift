import Foundation

/// What Claude Code's own status-line figures (`ClaudeRateLimits`) say about a limit banner linkC
/// reads off a Claude screen. The figures are the authority: a line on the screen that merely looks
/// like a banner (tool output from another CLI, an agent quoting an error) is not a limit while a
/// current reading says no window is spent.
///
/// A reading is current when it was taken within `AgentUsage.staleAfter` — the one line the app
/// already draws between a number it may present and one that might no longer be true. Within a
/// reading, a window whose reset has passed describes a window that has moved on, so it is left
/// out, as `AgentUsage.windowNeedingWarning` and `LimitCooldown` leave it out; so is a window with
/// no percent. A window counts as spent from `LimitCooldown.exhaustedThreshold`, where a provider's
/// reporting rounds to 100.
public enum ClaudeLimitEvidence: Equatable, Sendable {
    /// No current reading, or none of its windows can speak: the screen is all there is to go on.
    case noEvidence
    /// A current reading, and no window in it is spent.
    case underLimit
    /// A current reading with this window spent.
    case atLimit(window: UsageWindow)

    public static func of(_ usage: AgentUsage?, now: Date) -> ClaudeLimitEvidence {
        guard let usage, !usage.isStale(at: now) else { return .noEvidence }
        let speaking = usage.windows.filter { window in
            guard window.usedPercent != nil else { return false }
            if let resetsAt = window.resetsAt, resetsAt <= now { return false }
            return true
        }
        guard !speaking.isEmpty else { return .noEvidence }
        if let spent = speaking.first(where: { ($0.usedPercent ?? 0) >= LimitCooldown.exhaustedThreshold }) {
            return .atLimit(window: spent)
        }
        return .underLimit
    }
}
