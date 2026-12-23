import Foundation

/// Which workers to close now. A worker holding no open task is closed once it is idle
/// (finished, ready, or waiting for input) and either it has been idle for a `completionGrace`
/// since its last task ended or it has sat idle for the `idleGrace` backstop. A session the user
/// opened is never closed, and neither is one still working, still running subagents (`SessionWork`)
/// or waiting on a prompt. Pure: `now` is injected.
public enum WorkerReaper {
    /// Long enough for back-to-back tasks and a follow-up to reuse a worker and its context.
    public static let idleGrace: TimeInterval = 10 * 60
    /// How long a worker lingers after its task reaches a final state: time for the report or
    /// notice to land, and for a quick follow-up task to reuse it. It must also have been idle for
    /// that long, so a worker that looked busy a moment ago is not closed on one idle reading.
    public static let completionGrace: TimeInterval = 60
    /// How long a manager stays after it goes idle. It holds what it learned leading the work, so the session that
    /// started it can come back with a follow-up; an agent's prompt cache lasts an hour at the longest.
    public static let managerGrace: TimeInterval = 60 * 60

    private static let idleStates: Set<SessionState> = [.ready, .finished, .waitingIdle]

    /// Idle: in an idle state with no subagents running. A worker whose own turn ended while its
    /// subagents still run is at work. A `limited` worker (linkC stopped it at its agent's usage limit)
    /// is idle in `.error` too: it sits at the limit banner, not at work.
    private static func isIdle(_ session: Session, subagents: Int, limited: Bool = false) -> Bool {
        if limited, session.state == .error { return true }
        return idleStates.contains(session.state) && !SessionWork.of(state: session.state, subagents: subagents).isAtWork
    }

    /// `tasks` is every task in the workspace, and `sent` those its sessions sent to a git worktree or another
    /// project. An open task holds the session it is assigned to
    /// and the one that delegated it (the report comes back there); a final one starts its
    /// completion grace. A queued or gating task a worker could take keeps
    /// it through the completion grace, so a follow-up is not raced by the close; the idle
    /// backstop does not wait for one.
    ///
    /// `lastTypedAt` is when linkC last typed into each session. linkC types only into a session
    /// that reads as idle, and the reading lags what it typed, so text typed in after the task
    /// ended (a peer note the worker may be acting on) keeps the worker from the completion rule
    /// and restarts the backstop's clock.
    ///
    /// `subagents` is how many a session runs now, and `subagentsEndedAt` when each session's last one
    /// ended. A worker usually resumes its own turn right after its subagents finish, so its idle time
    /// counts from that moment, however long it sat before: both graces start over at the drop.
    ///
    /// `limited` is the sessions linkC left in `.error` at a usage limit. Once the task such a worker held
    /// has moved to another agent or been cancelled, nothing is left for it to do, and it closes on the
    /// same graces as any idle worker instead of sitting open until the limit ends. A task still open with
    /// it (one that names a model, or a manager's, is never moved) keeps it, as it keeps any worker.
    ///
    /// A manager is closed only by `managerGrace`, unless a limit stopped it.
    public static func closable(
        sessions: [Session], tasks: [TaskRecord], sent: [SentTask] = [], lastTypedAt: [String: Date], subagents: (Session) -> Int,
        subagentsEndedAt: [String: Date], limited: Set<String> = [], now: Date
    ) -> [String] {
        let open = tasks.filter { $0.state.isOpen }
        // A limited worker cannot take a task queued for it until the limit ends, so that task holds it too.
        let holders = Set(open.compactMap(\.assigneeSessionId)).union(open.compactMap(\.fromSessionId))
            .union(open.compactMap(\.targetSessionId).filter(limited.contains))
            .union(sent.filter(\.isAwaited).compactMap(\.fromSessionId))
        let unassigned = open.filter { $0.assigneeSessionId == nil }
        let lastEnded = latestEnds(in: tasks)
        return sessions
            .filter { session in
                guard session.isWorker, !holders.contains(session.id),
                      isIdle(session, subagents: subagents(session), limited: limited.contains(session.id)) else { return false }
                let typed = lastTypedAt[session.id]
                let dropped = subagentsEndedAt[session.id] ?? .distantPast
                let idleSince = max(session.stateChangedAt, typed ?? .distantPast, dropped)
                if session.isManager, !limited.contains(session.id) { return now.timeIntervalSince(idleSince) >= managerGrace }
                if now.timeIntervalSince(idleSince) >= idleGrace { return true }
                guard let ended = lastEnded[session.id] else { return false }
                if let typed, typed > ended { return false }
                guard now.timeIntervalSince(max(ended, session.stateChangedAt, dropped)) >= completionGrace else { return false }
                return !unassigned.contains { session.canCarry($0) }
            }
            .map(\.id)
    }

    /// When each session's latest task reached a final state: its finish time, or its creation for
    /// a row that has none.
    private static func latestEnds(in tasks: [TaskRecord]) -> [String: Date] {
        var lastEnded: [String: Date] = [:]
        for task in tasks where !task.state.isOpen {
            guard let assignee = task.assigneeSessionId else { continue }
            lastEnded[assignee] = max(lastEnded[assignee] ?? .distantPast, task.finishedAt ?? task.createdAt)
        }
        return lastEnded
    }

    /// What to do about a request to close `task`'s worker. `session` is the task's assignee as the
    /// app knows it (nil once it is gone) and `onScreen` says whether the user is looking at it.
    /// `lastTypedAt` is when linkC last typed into it. The delegator is answered at once, so a
    /// worker that is busy, or that may be acting on what linkC typed in, is refused; the worker's
    /// own request is made mid-turn by definition, so it waits for the turn to settle. `subagents`
    /// is how many the session runs now. `limited` says linkC stopped it at its agent's usage limit,
    /// where it is not busy.
    public static func decision(
        for request: CloseRequest, task: TaskRecord, among tasks: [TaskRecord], sent: [SentTask] = [],
        session: Session?, onScreen: Bool, lastTypedAt: Date?, subagents: Int, limited: Bool = false
    ) -> CloseDecision {
        if task.assigneeSessionId != nil, session == nil { return .alreadyClosed }
        if let reason = CloseRequest.refusal(for: task, among: tasks, sent: sent) { return .refuse(reason) }
        guard let session else { return .alreadyClosed }
        guard session.isWorker else {
            return .refuse("that session is not a worker linkC launched for a task (a session you started yourself, or one you took over by typing into it), and linkC never closes those.")
        }
        guard !onScreen else {
            return .refuse("it is open on screen, and linkC never closes the session on screen.")
        }
        // A delegator who cancelled the task and now asks to close its worker is stopping that work.
        // Cancelling only queues a stop notice, which is typed once the worker reads as idle, so a worker
        // busy on the task never sees it; and the notice, once typed, is itself text typed after the task
        // ended. Neither the busy hold nor the typed-into hold below applies: nothing the worker is doing
        // is wanted. The worker's own request still waits for its turn to settle.
        if request.by == .delegator, task.state == .cancelled { return .close(sessionId: session.id) }
        func hold(_ reason: String) -> CloseDecision {
            switch request.by {
            case .worker: return .wait
            case .delegator: return .refuse(reason)
            }
        }
        guard isIdle(session, subagents: subagents, limited: limited) else {
            // An idle state that only its subagents hold at work: say so, and when it will close.
            if idleStates.contains(session.state) {
                return hold("it is not idle: it is still running \(SessionWork.words(subagents)), and \(session.isManager ? "a manager" : "a worker") closes by itself \(session.isManager ? "an hour after" : "once") \(subagents == 1 ? "it ends" : "they end").")
            }
            return hold("it is not idle (still working or waiting on a prompt); \(session.isManager ? "a manager also closes by itself once it has been idle for an hour" : "a worker also closes by itself about a minute after its task ends").")
        }
        // Its idle reading dates from before what linkC typed in, or from before its task ended
        // when the text came after: it may be acting on it. (A task not yet settled has no end.)
        // A manager stays for follow-ups, all of them typed after its task ended: one it has answered since,
        // going idle again, does not hold it.
        let ended = task.state.isOpen || session.isManager ? nil : latestEnds(in: tasks)[session.id]
        let settledAt = min(session.stateChangedAt, ended ?? .distantFuture)
        if let typed = lastTypedAt, typed > settledAt {
            return hold("linkC typed into it after its task ended, so it may still be acting on that; it closes by itself once it has been idle for \(session.isManager ? "an hour" : "ten minutes").")
        }
        return .close(sessionId: session.id)
    }
}

/// What the relay does with a request to close a worker.
public enum CloseDecision: Equatable, Sendable {
    case close(sessionId: String)
    /// The session is already gone, so the request is met.
    case alreadyClosed
    /// Not yet: ask again on a later pass.
    case wait
    case refuse(String)
}
