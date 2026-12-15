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

    /// The commits made since the task started, newest first, or why they could not be read.
    public static func commitSummary(_ commits: Result<[GitCommit], any Error>) -> String {
        switch commits {
        case .failure(let error):
            return "Commits since it started could not be read: \(error.localizedDescription)."
        case .success(let commits) where commits.isEmpty:
            return "No commits since it started."
        case .success(let commits):
            var items = commits.prefix(commitsListed).map { "\($0.sha.prefix(7)) \($0.subject)" }
            if commits.count > commitsListed { items.append("+\(commits.count - commitsListed) more") }
            return "Commits since it started: \(items.joined(separator: "; "))."
        }
    }

    /// The line the delegator is sent on the second silent turn. It is read when the delegator is next idle, so it
    /// names the state at turn end and leaves the current one to `linkc_get_task`.
    public static func delegatorLine(worker: AgentKind, task: TaskRecord, commits: String) -> String {
        "\(worker.displayName) turn ended without a report again after linkC nudged it; "
            + "the task was \(task.state.rawValue) at that point. \(commits) "
            + "linkc_get_task(\"\(task.id)\") shows where it stands now, or linkc_cancel_task(\"\(task.id)\")."
    }
}
