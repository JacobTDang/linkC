import Foundation

/// How many sessions work, want you, or are coral, counted from what their rows say, so the hint bar and
/// the menu bar agree with the sidebar. A session held at work by running subagents counts as working,
/// not as wanting you.
public struct SessionCounts: Equatable, Sendable {
    /// At work.
    public let working: Int
    /// Waiting on you, an error excluded.
    public let needsYou: Int
    /// Waiting on you or in error: what tints the menu bar.
    public let coral: Int

    public init(working: Int, needsYou: Int, coral: Int) {
        self.working = working
        self.needsYou = needsYou
        self.coral = coral
    }

    public init(_ statuses: [SessionRowStatus]) {
        self.init(
            working: statuses.count { $0.tone == .working },
            needsYou: statuses.count { $0.tone == .attention },
            coral: statuses.count(where: \.isCoral))
    }
}
