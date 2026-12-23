import Foundation

extension AppCoordinator {
    /// Closes this workspace's workers: those a delegator or the worker itself asked to close, those
    /// idle for `WorkerReaper.completionGrace` since their tasks ended, and those that have sat idle
    /// with no open task for `WorkerReaper.idleGrace`. A relay phase: returns `true` when the inbox lock
    /// was still contended after `relayLockTimeout`, so the tick stops there; any other failure is
    /// logged and closes nothing. It runs before `dispatchTasks`, so a worker idle past the backstop
    /// can be closed in the tick a new task was queued for it; the next tick picks or spawns
    /// another. A finished worker a queued task could take is kept for that task instead.
    @discardableResult
    func reapIdleWorkers(workspacePath: String, inboxStore: InboxStore) -> Bool {
        // Like every relay phase: a store read would recreate a deleted workspace on disk.
        guard workspaceExists(workspacePath) else { return false }
        let norm = ProjectPath.canonical(workspacePath)
        let tasks: [TaskRecord], sent: [SentTask]
        do {
            let inbox = try inboxStore.load(timeout: Self.relayLockTimeout)
            (tasks, sent) = (inbox.tasks, inbox.sentTasks)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] reapIdleWorkers: tasks — %@", String(describing: error))
            return false
        }
        if answerCloseRequests(tasks: tasks, sent: sent, inboxStore: inboxStore, workspacePath: norm) { return true }
        // With no session here, there is nothing to reap; close requests above may still come from an outside delegator.
        guard store.sessions.contains(where: { $0.cwd == norm }) else { return false }
        let workers = store.sessions.filter {
            $0.isWorker && $0.cwd == norm
        }
        let at = now()
        let closable = WorkerReaper.closable(
            sessions: workers, tasks: tasks, sent: sent, lastTypedAt: lastInjectionAt,
            subagents: { [usageTracker, at] in usageTracker?.runningSubagents($0.id, now: at) ?? 0 },
            subagentsEndedAt: Dictionary(uniqueKeysWithValues: workers.compactMap { worker in
                usageTracker?.subagentsEndedAt(worker.id, now: at).map { (worker.id, $0) }
            }), limited: limitedWorkers, now: at)
        for id in closable {
            // Only typing into a worker clears `isWorker`, so a worker the user opens or watches
            // stays a worker; the reaper still never closes the one on screen.
            guard id != terminals.selectedId else { continue }
            NSLog("[linkC relay] closing finished worker %@ in %@", id, workspacePath)
            let agent = store.session(id: id)?.agentKind
            let stoppedAtLimit = limitedWorkers.contains(id)
            stopSession(id)
            postWorkerClosed(agent, in: norm, because: stoppedAtLimit
                ? "Its agent hit a usage limit, and its task is no longer with it."
                : "It sat idle after its work ended.")
        }
        return false
    }

    /// Decides every pending close request in `tasks` and writes the answer back on the task, for
    /// the tool that asked to read. A request that has to wait stays pending. Returns `true` when
    /// the inbox lock was still contended after `relayLockTimeout`; the request is then decided
    /// again next tick, and a session already closed reads as closed.
    private func answerCloseRequests(
        tasks: [TaskRecord], sent: [SentTask], inboxStore: InboxStore, workspacePath norm: String
    ) -> Bool {
        for task in tasks {
            guard let request = task.closeRequest, request.isPending else { continue }
            let session = task.assigneeSessionId.flatMap { store.session(id: $0) }
            let onScreen = session.map { $0.id == terminals.selectedId } ?? false
            let outcome: CloseRequest.Outcome
            switch WorkerReaper.decision(
                for: request, task: task, among: tasks, sent: sent, session: session, onScreen: onScreen,
                lastTypedAt: session.flatMap { lastInjectionAt[$0.id] },
                subagents: session.flatMap { usageTracker?.runningSubagents($0.id, now: now()) } ?? 0,
                limited: session.map { limitedWorkers.contains($0.id) } ?? false) {
            case .wait:
                continue
            case .close(let sessionId):
                NSLog("[linkC relay] closing worker %@ on request for task %@", sessionId, task.shortId)
                let agent = store.session(id: sessionId)?.agentKind
                stopSession(sessionId)
                postWorkerClosed(agent, in: norm, because: "Closed on request for task \(task.shortId).")
                outcome = .closed(at: now())
            case .alreadyClosed:
                outcome = .closed(at: now())
            case .refuse(let reason):
                NSLog("[linkC relay] not closing the worker for task %@: %@", task.shortId, reason)
                outcome = .refused(reason)
            }
            do {
                try inboxStore.resolveCloseRequest(taskId: task.id, outcome: outcome, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] answerCloseRequests: task %@ — %@", task.shortId, String(describing: error))
            }
        }
        return false
    }

    /// A Discord-only event for a worker linkC just closed (spec §2).
    private func postWorkerClosed(_ agent: AgentKind?, in folder: String, because reason: String) {
        notifications.postEvent(LinkCEvent(
            kind: .workerClosed, tone: .info, title: "\(agent?.shortName ?? "A") worker closed",
            body: reason, project: folder, at: now()))
    }
}
