import Foundation

/// Whether a session reads as at work, in every view: its own turn works, or subagents it started
/// still run after its own turn ended. A permission wait or an error comes first, so a session
/// blocked on either never reads as at work, however many subagents run, and neither does one that
/// is only starting (a restored session has no history yet). This is the one place the rule lives; the agent cards, the sidebar rows and dots, the tabs and the counts all ask it.
public enum SessionWork: Equatable, Sendable {
    /// Its own turn works.
    case turn
    /// Its own turn is not working and this many subagents still run.
    case subagents(Int)
    /// Neither: the session reads as its own state says.
    case notAtWork

    /// `subagents` is how many run now; zero or fewer is none. An ended session has nothing running, and
    /// a starting one reads as starting.
    public static func of(state: SessionState, subagents: Int) -> SessionWork {
        switch state {
        case .working: return .turn
        case .waitingPermission, .error, .ended, .starting: return .notAtWork
        case .ready, .waitingIdle, .finished: return held(by: subagents)
        }
    }

    /// The rule for a state this build does not know, which only the coarse activity describes.
    public static func of(activity: KnownProject.OpenSession.Activity, subagents: Int) -> SessionWork {
        switch activity {
        case .busy: return .turn
        case .idle: return held(by: subagents)
        case .starting: return .notAtWork
        }
    }

    public var isAtWork: Bool { self != .notAtWork }

    /// The state a view that reads one state word shows: `working` while subagents hold the session at
    /// work, else its own `state`.
    public static func shown(state: SessionState, subagents: Int) -> SessionState {
        if case .subagents = of(state: state, subagents: subagents) { return .working }
        return state
    }

    /// "1 subagent", "2 subagents".
    public static func words(_ count: Int) -> String {
        "\(count) subagent\(count == 1 ? "" : "s")"
    }

    private static func held(by subagents: Int) -> SessionWork {
        subagents > 0 ? .subagents(subagents) : .notAtWork
    }
}
