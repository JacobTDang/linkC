import Foundation

/// What became of the work of a session its agent's usage limit stopped, for its row: its screen shows only the
/// agent's banner, which reads as if nobody had noticed.
public enum LimitedWork {
    /// "rate limited", and what became of the work when that is known.
    public static func label(_ work: String?) -> String {
        ["rate limited", work].compactMap { $0 }.joined(separator: " · ")
    }

    /// "moved to agy" while another agent has the task, "manager told" once the line about the limit has been typed
    /// to the session that sent it (`role` names that session's role). nil for a session with no task here, and until
    /// one of these is so.
    public static func words(for sessionId: String, agent: AgentKind, in inbox: Inbox, now: Date = Date(),
                             role: (String) -> SessionRole?) -> String? {
        guard let task = inbox.tasks.last(where: { $0.assigneeSessionId == sessionId }),
              let limit = inbox.liveLimit(for: agent, now: now) else { return nil }
        let copy = task.reroutedTo.flatMap { id in inbox.tasks.first { $0.id == id } }
        if let copy, copy.state != .cancelled, copy.state != .failed { return "moved to \(copy.toAgent.rawValue)" }
        let told = inbox.messages.contains {
            $0.kind == .completion && $0.status == .delivered && $0.toSessionId == nil && $0.toAgent == task.fromAgent
                && ($0.taskId == task.id || $0.taskId == copy?.id) && $0.createdAt >= limit.limitedAt
        }
        return told ? "\(task.fromSessionId.flatMap(role)?.rawValue ?? "sender") told" : nil
    }
}
