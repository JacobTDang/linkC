import Foundation

/// The stuck-task watchdog: reports a task that is out with a worker but no longer moving. It
/// never cancels, reassigns, or retries — the whole action is one line to the delegating agent and
/// one notification to the user, once per stuck spell.
extension AppCoordinator {
    /// Delivered this long ago without the worker starting it.
    static let neverStartedThreshold: TimeInterval = 10 * 60
    /// The worker has been sitting on a prompt this long.
    static let waitingOnUserThreshold: TimeInterval = 5 * 60
    /// The worker says it is working but its screen has not changed for this long.
    static let goneQuietThreshold: TimeInterval = 15 * 60
    /// A notice queued this long with nobody able to take it is worth telling the user about.
    static let noticeCannotLandThreshold: TimeInterval = 5 * 60

    /// Why a task looks stuck, in the words the delegator and the user are told.
    enum StuckReason: String, Equatable {
        case neverStarted = "delivered 10m ago and never started"
        case waitingOnUser = "its worker has been waiting on a prompt for 5m"
        case goneQuiet = "its worker's screen has not changed for 15m"
        case workerErrored = "its worker stopped on an error or a usage limit"
        case workerLimited = "its worker reached its usage limit"
    }

    /// The reason `task` looks stuck at `date`, or nil while it is still moving. A long quiet test
    /// run is indistinguishable from a hang from outside, so those two wait out a threshold. A
    /// worker in `.error` stopped on an API error or on a usage limit that kept its task with it;
    /// the task makes no progress until someone steps in or the limit clears, so that one is
    /// reported the very next tick.
    func stuckReason(for task: TaskRecord, at date: Date) -> StuckReason? {
        if task.state == .delivered, let deliveredAt = task.deliveredAt,
           date.timeIntervalSince(deliveredAt) > Self.neverStartedThreshold {
            return .neverStarted
        }
        guard let sessionId = task.assigneeSessionId, let session = store.session(id: sessionId) else { return nil }
        if session.state == .error {
            return limitedWorkers.contains(sessionId) ? .workerLimited : .workerErrored
        }
        if session.state == .waitingPermission,
           date.timeIntervalSince(session.stateChangedAt) > Self.waitingOnUserThreshold {
            return .waitingOnUser
        }
        if session.state == .working, let since = screenUnchangedSince(sessionId),
           date.timeIntervalSince(since) > Self.goneQuietThreshold {
            return .goneQuiet
        }
        return nil
    }

    /// One watchdog pass over `workspacePath`'s open tasks. Returns `true` when the inbox lock was
    /// still contended after `Self.relayLockTimeout`, which ends the tick.
    @discardableResult
    func watchStuckTasks(workspacePath: String, inboxStore: InboxStore) -> Bool {
        guard workspaceExists(workspacePath) else { return false }
        let open: [TaskRecord]
        do {
            open = try inboxStore.openTasks(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] watchStuckTasks: open tasks — %@", String(describing: error))
            return false
        }

        let date = now()
        var reported: [StuckReason] = []
        for task in open where task.state == .delivered || task.state == .started {
            do {
                guard let reason = stuckReason(for: task, at: date) else {
                    // Moving again: clear the mark so a later stall is reported.
                    if task.stuckNotifiedAt != nil {
                        try inboxStore.setStuckNotified(taskId: task.id, at: nil, timeout: Self.relayLockTimeout)
                    }
                    continue
                }
                let worker = task.assigneeSessionId.flatMap(store.session(id:))
                // A limit that came after another stall was told is news.
                if let told = task.stuckNotifiedAt {
                    guard reason == .workerLimited, let worker, told < worker.stateChangedAt else { continue }
                }
                var body = try "Task \(task.shortId) looks stuck: \(words(for: reason, task: task, worker: worker, inboxStore: inboxStore)). "
                    + "linkc_get_task(\"\(task.id)\") or linkc_cancel_task(\"\(task.id)\")."
                // Handing the work to another agent without cancelling this task would leave its worker
                // open at the limit: a cancelled task is what lets linkC close it.
                if reason == .workerLimited, worker?.isWorker == true {
                    body += " Cancel it before giving the work to another agent: linkC then closes its worker."
                }
                try inboxStore.notifyStuck(taskId: task.id, body: body, at: date, timeout: Self.relayLockTimeout)
                reported.append(reason)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] watchStuckTasks: task %@ — %@", task.shortId, String(describing: error))
            }
        }

        if !reported.isEmpty {
            var seen: Set<String> = []
            let reasons = reported.map(\.rawValue).filter { seen.insert($0).inserted }
            notifications.post(
                title: "linkC: \(reported.count) task(s) look stuck",
                body: "\(reasons.joined(separator: "; ")). The delegating agent was told.",
                project: workspacePath
            )
        }
        return false
    }

    /// `reason` as the delegator of `task` reads it: for a usage limit, whose it is, when it ends and what becomes of
    /// the task then.
    private func words(for reason: StuckReason, task: TaskRecord, worker: Session?, inboxStore: InboxStore) throws -> String {
        guard reason == .workerLimited, let worker else { return reason.rawValue }
        let limit = try inboxStore.isAgentLimited(agent: worker.agentKind, model: worker.model, timeout: Self.relayLockTimeout)
        return "\(worker.agentKind.displayName) reached its usage limit"
            + (limit.map { " until \(MCPServer.limitEndText($0.cooldownExpiresAt))" } ?? "")
            + (limitHeldTasks[worker.id] == task.id ? "; it carries on by itself then" : ", and linkC could not move the task to another agent")
    }

    /// Tells the user once that a message cannot reach its agent — blocked on a prompt, busy past
    /// the threshold, or no session of that kind alive. Task briefs are excluded: they spawn. `reason`, when the
    /// caller knows what holds the message, is the whole text of the notice; the default says no session is free.
    func noteUndeliveredNotice(_ message: PendingMessage, workspacePath: String, inboxStore: InboxStore, reason: String? = nil) {
        guard message.kind != .task,
              now().timeIntervalSince(message.createdAt) > Self.noticeCannotLandThreshold,
              !(undeliveredNoticesReported[workspacePath]?.contains(message.id) ?? false) else { return }
        // A task's own notice for a delegator that was never a linkC session (an agent started in a shell or
        // another terminal app) has nowhere to land by design: that delegator follows the task with
        // linkc_get_task. Nothing to warn about; remember it so it isn't looked up again.
        if let taskId = message.taskId {
            do {
                if let task = try inboxStore.task(id: taskId, timeout: Self.relayLockTimeout),
                   task.fromSessionId == nil, task.fromAgent == message.toAgent {
                    undeliveredNoticesReported[workspacePath, default: []].insert(message.id)
                    return
                }
            } catch {
                if isRelayLockTimeout(error) { return }
                NSLog("[linkC relay] noteUndeliveredNotice: task %@ — %@", taskId, String(describing: error))
            }
        }
        undeliveredNoticesReported[workspacePath, default: []].insert(message.id)
        notifications.post(
            title: "linkC: \(message.toAgent.displayName) has not seen a notice",
            body: reason ?? "A message has been waiting 5m — no \(message.toAgent.displayName) session is free to take it.",
            project: workspacePath
        )
    }
}
