import Foundation

/// What the panel refreshes while it is on screen.
public enum PanelRefresh: CaseIterable, Hashable, Sendable {
    case sessions
    case servers
    case updateCheck
    case codexUsage
    case agyUsage
    case dshUsage
    case openCodeUsage

    /// How long a refresh's result stays fresh.
    var interval: TimeInterval {
        switch self {
        case .sessions: 5
        // Docker state drifts slowly; every 15s keeps the Tool servers screen honest cheaply.
        case .servers: 15
        // Every 30s is live enough for noticing a fresh build.
        case .updateCheck: 30
        // Codex writes its snapshot every turn; five minutes is live enough to read it.
        case .codexUsage: 300
        // agy, OpenRouter and OpenCode are asked, not read from a file: five minutes keeps a quota fresh enough
        // for a glance without a process or a request every few seconds.
        case .agyUsage, .dshUsage, .openCodeUsage: 300
        }
    }
}

/// Each refresh runs at its own interval from when it last ran, so a panel that comes and goes (another
/// Space, the app hidden) costs no more than one left open, and still reaches its slow refreshes.
public struct RefreshSchedule: Sendable {
    /// Half the panel's 5 s tick. A busy main thread runs one tick's refreshes late while the next tick
    /// still fires on time, so a run can land up to a tick early against the last one; without the slack
    /// it would wait a whole extra tick.
    private static let tolerance: TimeInterval = 2.5
    private var lastRun: [PanelRefresh: Date] = [:]

    public static var panel: RefreshSchedule { RefreshSchedule() }

    /// The refreshes due at `now`, in declaration order, recorded as run at `now`. A refresh is due when it
    /// has never run, its interval has passed since it last did, or the clock has been set back past its
    /// last run.
    public mutating func takeDue(at now: Date) -> [PanelRefresh] {
        let due = PanelRefresh.allCases.filter { refresh in
            guard let previous = lastRun[refresh] else { return true }
            let elapsed = now.timeIntervalSince(previous)
            return elapsed < 0 || elapsed >= refresh.interval - Self.tolerance
        }
        for refresh in due { lastRun[refresh] = now }
        return due
    }
}
