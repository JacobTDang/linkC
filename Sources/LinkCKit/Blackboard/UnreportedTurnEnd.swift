import Foundation

/// What linkC does when an assignee's turn ends while its task is still open and unreported. The first such
/// turn nudges the worker; the next one tells the delegator, with the commits made since the task started.
public enum UnreportedTurnEnd {
    public enum Step: Equatable, Sendable {
        case nothing
        case nudgeWorker
        case tellDelegator
    }

    /// The most commits the delegator's line lists by name; the rest are counted.
    public static let commitsListed = 5

    public static func step(for task: TaskRecord) -> Step {
        guard task.state == .delivered || task.state == .started, !task.unreportedTurnEndNotified else { return .nothing }
        return task.unreportedTurnEndNudgedAt == nil ? .nudgeWorker : .tellDelegator
    }

    /// The one line typed into the worker's session.
    public static func nudge(for task: TaskRecord) -> String {
        "\(LinkCFrame.taskPrefix) \(task.shortId)] Your turn ended with this task still open. "
            + "If it is done, report with linkc_complete_task. If not, keep going."
    }

    /// Why the delegator is told.
    public enum Reason: Equatable, Sendable {
        /// The worker was nudged and its next turn ended without a report too.
        case silentAfterNudge
        /// No nudge was typed, for the reason given; nothing would try it again.
        case nudgeHeld(String)
        /// The nudge was typed but the inbox did not record it, for the error given.
        case nudgeNotRecorded(String)
    }

    /// The commits made in `folder` since the task started, newest first, or why they could not be read. It names
    /// the branch and folder it looked in: a worker committing elsewhere has commits this does not see.
    public static func commitSummary(_ log: Result<CommitLog, any Error>, folder: String) -> String {
        switch log {
        case .failure(let error):
            return "Commits in \(folder) since it started could not be read: \(error.localizedDescription)."
        case .success(let log):
            let place = "on \(log.branch ?? "a detached HEAD") in \(folder)"
            guard !log.commits.isEmpty else { return "No commits \(place) since it started." }
            var items = log.commits.map { "\($0.sha.prefix(7)) \($0.subject)" }
            if log.total > log.commits.count { items.append("+\(log.total - log.commits.count) more") }
            return "Commits \(place) since it started: \(items.joined(separator: "; "))."
        }
    }

    /// The line the delegator is sent. It is read when the delegator is next idle, so it names the state at turn
    /// end and leaves the current one to `linkc_get_task`.
    public static func delegatorLine(worker: AgentKind, task: TaskRecord, commits: String, reason: Reason) -> String {
        let opening: String
        switch reason {
        case .silentAfterNudge:
            opening = "\(worker.displayName) turn ended without a report again after linkC nudged it"
        case .nudgeHeld(let why):
            opening = "\(worker.displayName) turn ended without a report; linkC did not nudge it because \(why)"
        case .nudgeNotRecorded(let error):
            opening = "\(worker.displayName) turn ended without a report; linkC nudged it but could not record the nudge "
                + "(\(error)), so you are told now"
        }
        return "\(opening); the task was \(task.state.rawValue) at that point. \(commits) "
            + "linkc_get_task(\"\(task.id)\") shows where it stands now, or linkc_cancel_task(\"\(task.id)\")."
    }
}
