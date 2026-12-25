import Foundation

/// Decides whether a state change should raise a notification.
/// Default policy: notify on entry to a "needs you" state UNLESS the user is actively
/// watching that session right now (panel open, linkC active, and its tab selected), or it is a worker that is
/// done: linkC tells whoever gave it the task.
public enum FocusPolicy {
    public static func shouldNotify(
        session: Session,
        enteredNotifiable: Bool,
        isWatchingThisSession: Bool,
        isWorker: Bool
    ) -> Bool {
        guard enteredNotifiable else { return false }
        if isWorker, session.state == .finished || session.state == .waitingIdle { return false }
        return !isWatchingThisSession
    }
}
