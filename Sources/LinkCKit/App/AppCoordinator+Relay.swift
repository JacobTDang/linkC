import Foundation

/// Task Protocol v2 relay: delivers tasks to exactly one assignee, relays short kind-tagged
/// messages, and expires what can no longer be delivered. Never reads terminal output.
extension AppCoordinator {
    /// Queued tasks older than this are expired rather than delivered.
    static let queuedTaskExpiry: TimeInterval = 60 * 60
    /// Verification runs in flight across all workspaces; each is a full build and test run.
    static let maxConcurrentVerifications = 2
    /// Lock-wait budget for every store call the relay tick itself makes. The default `InboxStore`
    /// timeout (5s) is sized for a person waiting on one CLI command, not for a `@MainActor` tick
    /// that runs every second or few across every workspace: eight to ten `linkc-mcp` processes
    /// write the same `inbox.json`, so a single slow writer would otherwise stall the whole UI for
    /// up to 5s, several times per tick. A contended lock is not a failure here — the tick simply
    /// skips and the next one, a second later (a contended pass keeps the cadence at one second,
    /// see `RelayWork`), retries — so this budget only needs to be short, not zero.
    /// Matches the blackboard heartbeat's own 0.5s timeout a few lines below in `sampleAgentStates`.
    static let relayLockTimeout: TimeInterval = 0.5
    /// Minimum time a session must have been paste-ready (see `TerminalSession.pasteReadySince`)
    /// before `dispatchTasks` will deliver to it. Measured against the real Claude CLI:
    /// bracketed-paste negotiation flips true roughly 250-300ms after start, but the CLI cannot
    /// actually consume input until roughly 1.5-2s after start — a brief delivered right at
    /// negotiation lands in a composer that isn't listening yet and is lost. 2 seconds covers
    /// the measured gap with margin. Production always uses this value; tests override the
    /// per-instance `deliverySettle` to 0 instead of sleeping. Public: it is the default for the
    /// public designated initializer's `deliverySettle` parameter, and the live test waits on it
    /// directly. Named separately from the instance property `deliverySettle` — a static and an
    /// instance member of the same name resolve unambiguously in Swift, but relying on that
    /// shadowing here would make the constant harder to spot; `defaultDeliverySettle` is the
    /// value, `deliverySettle` is whatever's actually in effect.
    public static let defaultDeliverySettle: TimeInterval = 2
    /// How long `dispatchTasks` will wait for an idle candidate session to negotiate bracketed
    /// paste before giving up on it. A CLI that never enables bracketed paste (an unsupported
    /// agent binary, a broken TERM) used to sit silently logging "waiting" every tick until the
    /// generic 60-minute `queuedTaskExpiry` finally caught it, with no reason more specific than
    /// "undelivered for 60m". Two minutes is generous next to the real negotiation window
    /// (`defaultDeliverySettle`'s doc: true readiness lands within ~2s) — anything still waiting
    /// this long genuinely never will.
    nonisolated static let pasteNegotiationTimeout: TimeInterval = 2 * 60

    /// One relay tick for `workspacePath`: expire, start verification, then deliver only if no
    /// run holds this checkout. A verification owns HEAD and the tree while it runs.
    ///
    /// Each phase gives up on the inbox lock after `Self.relayLockTimeout` rather than the store's
    /// default 5s. A timeout there is not a failure — the row it would have touched just waits for
    /// the next tick — but once one phase hits a contended lock, the others almost certainly would
    /// too (it's the same file), so the tick stops rather than paying the wait four times over.
    public func processPendingMessages(workspacePath: String) {
        let norm = ProjectPath.canonical(workspacePath)
        let inboxStore = InboxStore(workspaceRoot: norm)
        relayWork.beginPass(in: norm)
        pollPasteReadiness(workspacePath: norm)
        guard !reportTaskEvents(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        guard !settleResolvableTasks(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        // Ahead of expiry, so a task that could be settled this very tick (a worker's own report,
        // a gate with nothing to gate) is settled with its real reason rather than expired with a
        // generic "lease lapsed" one, just because its lease or budget happened to run out first.
        guard !expireTasks(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        // After expiry, so a task that is already dead is failed rather than reported stuck.
        guard !watchStuckTasks(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        settleWaitedTurnEnds(workspacePath: norm, inboxStore: inboxStore)
        guard !reapIdleWorkers(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        guard !launchVerifications(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        guard !dispatchTasks(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        guard !sendPendingDelegatorNotices(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        // After the delegator notices above are queued, so one about a task from another project leaves
        // for home in the same pass.
        guard !forwardNoticesHome(workspacePath: norm, inboxStore: inboxStore) else {
            return logRelayLockContention(workspacePath: norm)
        }
        if dispatchMessages(workspacePath: norm, inboxStore: inboxStore) {
            logRelayLockContention(workspacePath: norm)
        }
    }

    /// Forwards notices about tasks that came from another project back to that project's inbox
    /// (spec 2026-11-11 cross-project §5.5). Returns true when the lock was contended.
    @discardableResult
    func forwardNoticesHome(workspacePath: String, inboxStore: InboxStore) -> Bool {
        guard workspaceExists(workspacePath) else { return false }
        let norm = ProjectPath.canonical(workspacePath)
        let pending: [PendingMessage]
        do {
            pending = try inboxStore.fetchPending(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] forwardNoticesHome: fetch — %@", String(describing: error))
            return false
        }
        for message in pending where Self.ownsForwardHome(message) {
            guard let taskId = message.taskId else { continue }
            let record: TaskRecord?
            do {
                record = try inboxStore.task(id: taskId, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] forwardNoticesHome: message %@ task lookup — %@", message.id, String(describing: error))
                continue
            }
            guard let task = record,
                  let fromProject = task.fromProject,
                  ProjectPath.canonical(fromProject) != norm else { continue }

            guard workspaceExists(fromProject) else {
                if failForwardedMessage(message, inboxStore: inboxStore) { return true }
                NSLog("[linkC relay] forwardNoticesHome: home project gone — %@", fromProject)
                continue
            }

            do {
                _ = try InboxStore(workspaceRoot: fromProject).receiveForwarded(message, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                // The home inbox cannot take it (a corrupt file, say), and the next tick would meet the
                // same error. Failing the local copy ends the retries; the log is the one report.
                if failForwardedMessage(message, inboxStore: inboxStore) { return true }
                NSLog("[linkC relay] forwardNoticesHome: message %@ could not be forwarded to %@, marked failed — %@",
                      message.id, fromProject, String(describing: error))
                continue
            }
            do {
                try inboxStore.markMessageDelivered(id: message.id, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] forwardNoticesHome: mark delivered — %@", String(describing: error))
                continue
            }
            // A notice about a task that is over is its report or end: the delegator has it now, so its record of
            // the task is closed, and the folder is no longer watched for it.
            if !task.state.isOpen { closeSentRecord(of: task, inProject: fromProject) }
        }
        return false
    }

    /// Closes `home`'s record of `task`, which sent it. A contended lock is left to the sweep, which closes the
    /// record of a task it finds over with nothing in its folder still to forward; any other failure is logged.
    private func closeSentRecord(of task: TaskRecord, inProject home: String) {
        do {
            try InboxStore(workspaceRoot: home).markSentClosed(taskId: task.id, timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return }
            NSLog("[linkC relay] forwardNoticesHome: task %@ is over, but %@'s record of it could not be closed — %@",
                  task.shortId, home, String(describing: error))
        }
    }

    /// Marks a notice that cannot go home as failed, so it leaves the queue. True when the lock was
    /// contended; any other error is logged, and the notice is tried again next tick.
    private func failForwardedMessage(_ message: PendingMessage, inboxStore: InboxStore) -> Bool {
        do {
            try inboxStore.markMessageFailed(id: message.id, timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] forwardNoticesHome: message %@ mark failed — %@", message.id, String(describing: error))
        }
        return false
    }

    /// A queued notice this phase forwards home: has a taskId, no toSessionId, and belongs to a
    /// cross-project task (checked by the caller against the local task row).
    static func ownsForwardHome(_ message: PendingMessage) -> Bool {
        message.taskId != nil && message.toSessionId == nil
    }

    /// True when `error` is the store's own lock-acquisition timeout rather than a real failure
    /// (a corrupt `inbox.json`, a missing row, an illegal transition, ...). `InboxStore` throws
    /// the typed `LinkCError.lockTimeout` case for this alone, so this checks the case, never the
    /// message text.
    func isRelayLockTimeout(_ error: Error) -> Bool {
        guard let linkCError = error as? LinkCError, case .lockTimeout = linkCError else { return false }
        return true
    }

    /// Touches `acceptsPaste` once per tick for every live session in this workspace, whether or
    /// not a task or message is currently pending for it. `TerminalSession.pasteReadySince` is
    /// set lazily on the first *read* of `acceptsPaste` (see its doc) — `dispatchTasks` used to be
    /// the only caller, gated behind a queued task existing, so a session that finished
    /// negotiating long before any work ever arrived paid the full settle margin all over again
    /// the moment work finally showed up, because the clock only started at that later read. No
    /// store I/O here — reads terminal state already held in memory.
    private func pollPasteReadiness(workspacePath: String) {
        for session in store.sessions where session.cwd == workspacePath && session.state != .ended {
            _ = terminals.session(id: session.id)?.acceptsPaste
        }
    }

    /// Posts the task changes in `workspacePath` since the last pass, for Discord only (spec §2.1). A relay
    /// phase: returns `true` when the inbox lock was still contended after `relayLockTimeout`, so the tick
    /// stops there. A read that fails keeps the last snapshot, so the next pass compares again: nothing is
    /// lost or repeated.
    @discardableResult
    func reportTaskEvents(workspacePath norm: String, inboxStore: InboxStore) -> Bool {
        // Like every relay phase: a store read would recreate a deleted workspace on disk.
        guard workspaceExists(norm) else { return false }
        let tasks: [TaskRecord]
        do {
            tasks = try inboxStore.load(timeout: Self.relayLockTimeout).tasks
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] reportTaskEvents: tasks — %@", String(describing: error))
            return false
        }
        for event in taskEvents.events(in: norm, tasks: tasks, at: now()) {
            notifications.postEvent(event)
        }
        return false
    }

    /// Logs once that this tick ended early because the inbox lock was still held by another
    /// writer after `Self.relayLockTimeout`. Never called more than once per `processPendingMessages`
    /// call — a permanently contended workspace must be visible, not merely idle every tick.
    private func logRelayLockContention(workspacePath: String) {
        relayWork.noteContention(in: workspacePath)
        NSLog("[linkC relay] processPendingMessages: %@ — inbox lock still contended after %.1fs; retrying next tick",
              workspacePath, Self.relayLockTimeout)
    }

    func isIdle(_ state: SessionState) -> Bool {
        switch state {
        case .ready, .finished, .waitingIdle: return true
        case .working, .starting, .waitingPermission, .error, .ended: return false
        }
    }

    /// The text injected into the assignee's terminal. Composed at injection time; never stored as a message.
    /// The first line is the marker linkC recognizes its own messages by; the blocks that follow each
    /// hold one kind of content, the sender's `context` first and the request near the end.
    /// `inGitRepository` is whether the worker's own folder is in a git repository: `linkc exclusive` takes a
    /// lock per repository, so a worker in none is not asked to use it.
    static func deliveryFrame(for task: TaskRecord, toManager: Bool = false, inGitRepository: Bool = true) -> String {
        let leads = toManager || task.isForManager
        let origin: String
        if let fromProject = task.fromProject {
            let name = URL(fileURLWithPath: fromProject).lastPathComponent
            origin = "[linkC task \(task.shortId) from \(name) · \(task.fromAgent.displayName)]"
        } else {
            origin = "[linkC task \(task.shortId) from \(task.fromAgent.displayName)]"
        }
        let summaryLimit = TaskReport.summaryLimit.withCommas
        let steps: [String]
        let reportRule: String
        if task.isQuestion {
            let name = task.fromProject.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "another project"
            steps = [
                "Call linkc_start_task(\"\(task.id)\") before you start, so the sender sees the question was picked up.",
                "Do not change any files: this is a question from \(name), not a work request.",
                "If you cannot answer from what you can see, say so and what you would need, rather than guessing.",
                "Answer with linkc_complete_task(\"\(task.id)\", status: \"done\", summary: <your answer>). linkC delivers the summary back to the asker.",
            ]
            reportRule = "summary: lead with the direct answer, then the evidence it rests on (file:line where you can). At most \(summaryLimit) characters."
        } else {
            var work = ["Call linkc_start_task(\"\(task.id)\") before you start, so the sender sees the task was picked up."]
            if leads { work += managerSteps(for: task) }
            if let v = task.verification {
                work.append("Work on branch \(v.branch). linkC checks your work by running `\(v.command)` at the commit you report, so do not modify: \(v.testPaths.joined(separator: ", ")).")
            }
            work.append("If something you need is missing or unclear, do not guess: report status \"failed\" and say what is missing in the summary, so the sender can resend with it.")
            if inGitRepository {
                work.append("Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.")
            }
            // A worker with no verification (no branch, nothing linkC will run) is very often not
            // working in a git checkout at all — asking it for a sha it may have no way to give is
            // demanding proof of something that was never required.
            let completionArgs = task.verification != nil ? "status, summary, sha" : "status, summary"
            work.append("When you finish, commit your work and call linkc_complete_task(\"\(task.id)\", \(completionArgs)). linkC reads the result only from that call.")
            work.append("Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.")
            steps = work
            reportRule = leads
                ? "Report with linkc_complete_task. summary: what was done and why, how it was checked, and anything left undone or for the sender to decide; say plainly if a check was skipped. Leave out the steps in between and who did them. At most \(summaryLimit) characters."
                : "Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most \(summaryLimit) characters."
        }
        let numbered = steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let format = task.outputFormat.map { "\($0)\n\n\(reportRule)" } ?? reportRule
        return LinkCFrame.compose(marker: origin, blocks: [
            LinkCFrame.block("context", task.context),
            LinkCFrame.block("instructions", numbered),
            LinkCFrame.block("task", task.prompt),
            LinkCFrame.block("output_format", format),
        ])
    }

    /// What a manager is told beyond what every worker is. The user's own rules may say that a linkC task is never
    /// passed on, which holds for workers.
    private static func managerSteps(for task: TaskRecord) -> [String] {
        var steps = [
            "You are the manager of this work. The session that sent it keeps its own context clean for the user, so the plan, the details and the checking are yours. A standing rule that a linkC task is not passed on is meant for workers, not for you.",
            "Split the work. Give each part that stands alone to a worker, one of your own subagents or another agent through linkc_delegate_task, and do yourself what is small or depends on another part. A worker sees none of this brief, so give it all it needs. You cannot start another manager.",
            "When only workers are left running, end your turn: linkC types each one's report into this session. Check what comes back before you build on it.",
        ]
        if let sender = task.fromSessionId {
            steps.append("If only the sender can decide something, ask it with linkc_send_message(session: \"\(sender)\") and carry on with what does not depend on the answer. Do not send progress notes.")
        } else {
            steps.append("Do not send progress notes: the sender hears from you once, when you report.")
        }
        return steps
    }

    // MARK: - Expiry

    /// True when `path` is an existing directory. Every relay step checks this first: the inbox
    /// lives inside the workspace, so a missing workspace has nothing to deliver and must never
    /// be recreated by a store write.
    func workspaceExists(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Returns `true` when the phase ended early because the inbox lock was still contended after
    /// `Self.relayLockTimeout` — the caller stops the tick there rather than logging per call.
    @discardableResult
    func expireTasks(workspacePath: String, inboxStore: InboxStore) -> Bool {
        guard workspaceExists(workspacePath) else { return false }
        let norm = ProjectPath.canonical(workspacePath)
        let open: [TaskRecord]
        do {
            open = try inboxStore.openTasks(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] expireTasks: open tasks — %@", String(describing: error))
            return false
        }
        guard !open.isEmpty else { return false }
        let now = Date()

        for task in open {
            // A run in flight is not a stale task. Its own timeout bounds it.
            let inFlightId = verificationsInFlight[norm] ?? verificationsInFlight[workspacePath]
            if inFlightId == task.id { continue }
            switch task.state {
            case .gating:
                if now.timeIntervalSince(task.createdAt) > Self.queuedTaskExpiry {
                    do {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: "gate did not run within 60m",
                            notifyBody: "expired — gate did not run within 60m", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "expired", reason: "gate did not run within 60m")
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] expireTasks: task %@ stale gate — %@", task.shortId, String(describing: error))
                    }
                }
            case .queued:
                // `queuedAt` is when the task actually entered `.queued` — creation for one with
                // no gate, or the moment its gate passed for one that started `.gating`. Falls
                // back to `createdAt` only for a row written before this field existed.
                if now.timeIntervalSince(task.queuedAt ?? task.createdAt) > Self.queuedTaskExpiry {
                    // dispatchTasks never even looks at a workspace's queue while a verification
                    // owns that checkout — for a different task, since this one's own run would
                    // have hit the `continue` above. "undelivered for 60m" would be untrue for a
                    // task that sat behind a held checkout rather than one nobody could deliver.
                    let reason = (verificationsInFlight[norm] != nil || verificationsInFlight[workspacePath] != nil)
                        ? "undelivered for 60m — held back by a verification in this workspace"
                        : "undelivered for 60m"
                    do {
                        try inboxStore.expireTask(taskId: task.id, reason: reason, timeout: Self.relayLockTimeout)
                        logTaskEnded(task, as: "expired", reason: reason)
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] expireTasks: task %@ stale queued — %@", task.shortId, String(describing: error))
                    }
                }
            case .delivered, .started:
                let assignee = task.assigneeSessionId.flatMap { store.session(id: $0) }
                let assigneeAlive = assignee.map { $0.state != .ended } ?? false
                if !assigneeAlive {
                    let reason = "assignee session ended before reporting"
                    do {
                        try inboxStore.failTaskAndNotify(
                            taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout
                        )
                        // A session leaves the list when its process exits or it is closed, and neither
                        // says why; this line is what names the session the task lost.
                        logTaskEnded(task, as: "failed", reason: "\(reason) (session \(task.assigneeSessionId ?? "none") "
                            + (assignee == nil ? "is no longer in the session list)" : "is marked ended)"))
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] expireTasks: task %@ dead assignee — %@", task.shortId, String(describing: error))
                    }
                } else if task.leaseExpiresAt < now {
                    do {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: "lease expired",
                            notifyBody: "expired — lease lapsed without a report", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "expired", reason: "lease expired")
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] expireTasks: task %@ expired lease — %@", task.shortId, String(describing: error))
                    }
                }
            case .reported:
                // A worker may exit after reporting, so only the lease applies here.
                if task.leaseExpiresAt < now {
                    do {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: "lease expired before verification",
                            notifyBody: "expired — lease lapsed before verification", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "expired", reason: "lease expired before verification")
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] expireTasks: task %@ reported lease — %@", task.shortId, String(describing: error))
                    }
                }
            case .done, .failed, .cancelled, .expired:
                break
            }
        }
        return false
    }

    /// One line in the log for a task linkC ended on its own, with the reason the task now carries,
    /// so what happened to it can be told from the log as well as from the inbox.
    func logTaskEnded(_ task: TaskRecord, as outcome: String, reason: String) {
        NSLog("[linkC relay] task %@ %@ — %@", task.shortId, outcome, reason)
    }

    func echo(_ body: String, for task: TaskRecord, inboxStore: InboxStore, timeout: TimeInterval = 5.0) throws {
        _ = try inboxStore.enqueue(
            from: task.toAgent,
            to: task.fromAgent,
            kind: .completion,
            taskId: task.id,
            body: body,
            report: task.report,
            timeout: timeout
        )
    }

    /// Types `text` into `sessionId`'s terminal as the start of its next stretch of work, the way a task is
    /// delivered. False when the text never reached the terminal.
    func typeWork(_ text: String, into sessionId: String) -> Bool {
        guard terminals.sendInput(sessionId: sessionId, text: text) else { return false }
        recordInjection(sessionId: sessionId, text: text, startsWork: true)
        store.updateState(id: sessionId, to: .working)
        return true
    }

    func injectionGapElapsed(sessionId: String) -> Bool {
        guard let last = lastInjectionAt[sessionId] else { return true }
        return now().timeIntervalSince(last) >= injectionGap
    }

    // MARK: - Tasks

    /// Returns `true` when the phase ended early because the inbox lock was still contended after
    /// `Self.relayLockTimeout` — the caller stops the tick there rather than logging per call.
    @discardableResult
    func dispatchTasks(workspacePath: String, inboxStore: InboxStore) -> Bool {
        guard workspaceExists(workspacePath) else { return false }
        let norm = ProjectPath.canonical(workspacePath)
        // A verification owns this checkout until it finishes: injecting a brief now would let a
        // worker edit the tree the verdict is about to be measured against.
        guard !verificationHoldsCheckout(norm, rawPath: workspacePath) else { return false }
        let open: [TaskRecord]
        do {
            open = try inboxStore.openTasks(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] dispatchTasks: open tasks — %@", String(describing: error))
            return false
        }
        let queued = open.filter { $0.state == .queued }
        forgetOpenCodeRefusals(in: norm, of: .task, keeping: Set(queued.map(\.id)))
        // A task is told about only while it is held: forget the ones that are gone from the queue.
        let queuedIds = Set(queued.map(\.id))
        limitHoldNoticesSent[norm] = limitHoldNoticesSent[norm]?.filter { queuedIds.contains($0.key) }
        guard !queued.isEmpty else { return false }

        // Each queued task claims its own session, or starts one (`WorkerClaims`). A session counts as
        // ready only once it can take a paste: the brief is always multi-line, so it must arrive as one
        // bracketed paste, never as raw text a line-oriented TUI would submit line by line. Negotiation
        // alone is not enough: a real CLI's flag flips well before it can actually consume input (see
        // `Self.defaultDeliverySettle`), so the session must also have been ready for the settle margin.
        // An idle session not ready yet is still claimed, so it is waited for rather than started past.
        let folderSessions = store.sessions.filter { $0.cwd == norm && $0.state != .ended }
        let holdingUnreported = Set(open.filter { $0.state == .delivered || $0.state == .started }.compactMap(\.assigneeSessionId))
        let ready = Set(folderSessions.filter {
            isIdle($0.state) && injectionGapElapsed(sessionId: $0.id) && pasteSettled(sessionId: $0.id)
                && !remoteControl.holds($0.id)
        }.map(\.id))
        let claims = WorkerClaims.plan(queued: queued, sessions: folderSessions, holdingUnreported: holdingUnreported,
                                       ready: ready, now: now())

        var loggedInjectionWait = false
        var launched: Set<String> = []
        var heldThisPass: Set<String> = []
        for task in queued {
            // Turned off while the task waited: nothing the queue does turns the agent on again.
            if let reason = liveModelSettings().disabledRefusal(for: task.toAgent) {
                do {
                    try inboxStore.failTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
                    logTaskEnded(task, as: "failed", reason: reason)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ disabled agent — %@", task.shortId, String(describing: error))
                }
                continue
            }
            // A pool limit holds back only tasks that would run on that pool. The delegator is told
            // the first time a task is held, with what is limited and what is not.
            let taskModel = modelForLimit(of: task)
            do {
                if let limit = try inboxStore.isAgentLimited(agent: task.toAgent, model: taskModel, timeout: Self.relayLockTimeout) {
                    NSLog("[linkC relay] dispatchTasks: task %@ waits — %@%@ is limited until %@ (%@)",
                          task.shortId, task.toAgent.displayName,
                          limit.pool.map { " \($0) pool" } ?? "",
                          limit.cooldownExpiresAt.description, limit.reason)
                    switch holdForLimit(task, limit: limit, model: taskModel, in: norm, inboxStore: inboxStore) {
                    case .held: heldThisPass.insert(task.id)
                    case .failed: break
                    case .contended: return true
                    }
                    continue
                }
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] dispatchTasks: task %@ limit check — %@", task.shortId, String(describing: error))
            }
            guard let claim = claims[task.id] else {
                NSLog("[linkC relay] dispatchTasks: task %@ has no claim this pass — waiting", task.shortId)
                continue
            }
            let assignee: String
            switch claim {
            case .deliver(let id):
                assignee = id
            case .awaitStart(let id):
                NSLog("[linkC relay] dispatchTasks: task %@ waits for %@ session %@ to start", task.shortId, task.toAgent.displayName, id)
                continue
            case .awaitBusy(let id):
                NSLog("[linkC relay] dispatchTasks: task %@ waits for %@ worker %@, which holds no task and is %@",
                      task.shortId, task.toAgent.displayName, id, store.session(id: id)?.state.rawValue ?? "gone")
                continue
            case .awaitLimited(let id):
                NSLog("[linkC relay] dispatchTasks: task %@ waits — %@ session %@ is rate-limited",
                      task.shortId, task.toAgent.displayName, id)
                // The session's own model decides which limit row holds it, whatever the task's tier maps to now.
                let sessionModel = store.session(id: id)?.model
                var sessionLimit: AgentLimitStatus?
                do {
                    sessionLimit = try inboxStore.isAgentLimited(
                        agent: task.toAgent, model: sessionModel, timeout: Self.relayLockTimeout)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ session limit check — %@", task.shortId, String(describing: error))
                }
                switch holdForLimit(task, limit: sessionLimit, model: sessionModel, sessionId: id, in: norm, inboxStore: inboxStore) {
                case .held: heldThisPass.insert(task.id)
                case .failed: break
                case .contended: return true
                }
                continue
            case .awaitReady(let id):
                // A Remote Control run is reading this session's screen: the task waits, however long it has been idle.
                if remoteControl.holds(id) { continue }
                if !injectionGapElapsed(sessionId: id) {
                    if !loggedInjectionWait {
                        NSLog("[linkC relay] dispatchTasks: waiting for the injection gap")
                        loggedInjectionWait = true
                    }
                    continue
                }
                // An idle session that has sat this long without ever negotiating bracketed paste
                // never will — a CLI that doesn't support it, or a broken TERM. Waiting out the
                // generic 60-minute queued expiry would bury the real reason behind "undelivered
                // for 60m"; fail this task now, with the reason that actually explains it, and
                // stop retrying it every tick. The wait is counted from when the session went idle,
                // so time the task spent queued behind workers still starting is not held against it.
                let idleSince = store.session(id: id)?.stateChangedAt ?? task.createdAt
                if now().timeIntervalSince(max(task.createdAt, idleSince)) > Self.pasteNegotiationTimeout {
                    let reason = "\(task.toAgent.displayName) never accepted pasted input"
                    do {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: reason, notifyBody: "expired — \(reason)", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "expired", reason: reason)
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] dispatchTasks: task %@ paste-negotiation timeout — %@", task.shortId, String(describing: error))
                    }
                    continue
                }
                NSLog("[linkC relay] dispatchTasks: task %@ has an idle session that has not settled after negotiating bracketed paste yet — waiting", task.shortId)
                continue
            case .awaitPinned:
                // A pinned task goes to its own session or nowhere: never to another, and no session is
                // launched for it. With its session gone before delivery there is nothing to deliver to.
                let target = task.targetSessionId ?? "none"
                if store.session(id: target).map({ $0.state == .ended }) ?? true {
                    let reason = "its session ended before the task was delivered"
                    do {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: reason, notifyBody: "expired — \(reason)", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "expired", reason: reason)
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] dispatchTasks: task %@ pinned session gone — %@", task.shortId, String(describing: error))
                    }
                } else {
                    NSLog("[linkC relay] dispatchTasks: task %@ is pinned to session %@, which cannot take it now — waiting",
                          task.shortId, target)
                }
                continue
            case .spawn:
                if spawnWorker(for: task, workspacePath: workspacePath, inboxStore: inboxStore, launched: &launched) { return true }
                continue
            }

            // The task stays queued while nothing runs in an adopted terminal: a shell would run its brief.
            if let session = store.session(id: assignee), !agentRunsInTerminal(session, purpose: "task \(task.shortId)") {
                continue
            }
            // And while the user is at an adopted terminal: the brief would land in their draft.
            if let session = store.session(id: assignee), userIsAtTerminal(of: session) { continue }
            do {
                try inboxStore.markTaskDelivered(taskId: task.id, sessionId: assignee, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] dispatchTasks: task %@ mark delivered — %@", task.shortId, String(describing: error))
                continue
            }
            bind(assignee, to: task, in: norm)
            // The worker's folder is the workspace: only sessions started there are given its tasks.
            let frame = Self.deliveryFrame(for: task, toManager: store.session(id: assignee)?.leads(task) ?? false,
                                           inGitRepository: GitClient.isRepository(URL(fileURLWithPath: norm)))
            // The mark above is a real disk write — under lock contention it can take up to
            // `Self.relayLockTimeout` — so the terminal confirmed live and settled just above can
            // still have gone stale (child exited, session torn down) by the time the text
            // actually goes in. `sendInput` reports that rather than failing silently: a task
            // left `.delivered` with nothing ever typed would sit invisibly stuck, since nothing
            // else moves it until its 4h lease lapses. Fail it loud and immediately instead —
            // `.delivered → .failed` is always a legal transition, so the delegator is told now,
            // with the real reason, rather than after a very long silence.
            if !typeWork(frame, into: assignee) {
                let reason = "delivery marked done but the text never reached \(task.toAgent.displayName)'s terminal"
                NSLog("[linkC relay] dispatchTasks: task %@ — %@", task.shortId, reason)
                do {
                    try inboxStore.failTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout
                    )
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ fail-after-lost-delivery — %@", task.shortId, String(describing: error))
                }
            }
        }
        // A task is told about again only if a later hold meets it: forget the ones no longer held.
        limitHoldNoticesSent[norm] = limitHoldNoticesSent[norm]?.filter { heldThisPass.contains($0.key) }
        return false
    }

    private func delegator(of task: TaskRecord) -> Session? { task.fromSessionId.flatMap { store.session(id: $0) } }

    /// A worker given `task` works for the session that delegated it, whoever it was started by. The user's own
    /// session stays theirs, and a manager is bound to the task it was started for.
    private func bind(_ sessionId: String, to task: TaskRecord, in folder: String) {
        guard let session = store.session(id: sessionId), session.isWorker, !session.isManager else { return }
        let origin = SessionOrigin(task, in: folder, parent: delegator(of: task))
        store.setOrigin(id: sessionId, to: origin)
        manifest.setOrigin(linkcId: sessionId, to: origin)
    }

    /// Whether `sessionId`'s terminal has negotiated bracketed paste and stayed ready for the settle margin.
    func pasteSettled(sessionId: String) -> Bool {
        guard let terminal = terminals.session(id: sessionId), terminal.acceptsPaste,
              let readySince = terminal.pasteReadySince else { return false }
        return now().timeIntervalSince(readySince) >= deliverySettle
    }

    /// Starts a worker for `task`, which found no free session. It is delivered on a later pass: a CLI
    /// needs seconds to reach its prompt, and a frame typed into a booting TUI is lost. The session stays
    /// `.starting` until its agent is really running: Claude's SessionStart hook, or `sampleAgentStates`
    /// for every other kind. At most one worker is launched per agent and tier in a pass (`launched`), so
    /// a CLI that exits at launch is retried once a pass, not once per queued task; each task still runs
    /// the checks before it, so a refusal is reported for every task. Returns `true` when the inbox lock
    /// timed out.
    private func spawnWorker(for task: TaskRecord, workspacePath: String, inboxStore: InboxStore, launched: inout Set<String>) -> Bool {
        // A tiered task whose tier no longer resolves to a model (settings edited while the task sat
        // queued) must not spawn an unpinned session: that session could never carry the task, so the
        // next pass would spawn another one, forever. Nor can it wait: nothing the queue does gives the
        // tier a model, so it fails now and its delegator is told what to set. A model is never invented.
        if let tier = task.tier, resolvedModel(for: task.toAgent, tier: tier) == nil {
            let reason = "\(task.toAgent.displayName)'s \(tier.label) tier has no model. Set one in Settings > Models."
            do {
                try inboxStore.failTaskAndNotify(
                    taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
                logTaskEnded(task, as: "failed", reason: reason)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] dispatchTasks: task %@ unconfigured tier — %@", task.shortId, String(describing: error))
            }
            return false
        }
        if task.toAgent == .opencode || task.toAgent == .kilo {
            let availability: OpenCodeModelAvailability
            if let model = task.model {
                availability = task.toAgent == .kilo
                    ? kiloModelAvailability(in: workspacePath, model: model, subject: model, remedy: "pick another free model")
                    : openCodeModelAvailability(in: workspacePath, model: model, subject: model, remedy: "pick another free model")
            } else {
                let tier = task.tier ?? defaultTier(for: task.toAgent)
                availability = task.toAgent == .kilo
                    ? kiloModelAvailability(in: workspacePath, tier: tier)
                    : openCodeModelAvailability(in: workspacePath, tier: tier)
            }
            switch availability {
            case .checking:
                return false
            case .available:
                break
            case .refused(let reason):
                // Waiting will not make the agent list the model: end the task with the reason, rather
                // than leave it queued for an hour behind a generic "undelivered". A task that names
                // its model fails: it was asked for something that cannot run.
                do {
                    if task.model != nil {
                        try inboxStore.failTaskAndNotify(
                            taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
                        logTaskEnded(task, as: "failed", reason: reason)
                    } else {
                        try inboxStore.expireTaskAndNotify(
                            taskId: task.id, reason: reason, notifyBody: "expired — \(reason)", timeout: Self.relayLockTimeout)
                        logTaskEnded(task, as: "expired", reason: reason)
                    }
                    lastSpawnFailure = SpawnFailure(agent: task.toAgent, workspacePath: workspacePath, error: reason)
                    notifications.post(title: Self.freeAgentRefusalTitle(for: task.toAgent), body: reason, project: workspacePath)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ %@ refusal — %@",
                          task.shortId, task.toAgent.rawValue, String(describing: error))
                }
                return false
            case .uncheckable(let reason):
                // The listing failed, so nothing is known about the model: the task waits (and expires
                // on its own like any queued task), and its delegator is told once.
                reportOpenCodeSpawnRefusal(reason, from: task.fromAgent, taskId: task.id,
                                           key: OpenCodeRefusalKey(workspace: ProjectPath.canonical(workspacePath), kind: .task, id: task.id),
                                           workspacePath: workspacePath, inboxStore: inboxStore, agent: task.toAgent)
                return false
            }
        }
        let launchKey = "\(task.toAgent.rawValue)|\(task.tier?.rawValue ?? "")|\(task.model ?? "")|\(task.effort?.rawValue ?? "")"
        guard launched.insert(launchKey).inserted else {
            NSLog("[linkC relay] dispatchTasks: task %@ waits for the next pass to start its %@ worker",
                  task.shortId, task.toAgent.displayName)
            return false
        }
        do {
            _ = try spawnTeammate(in: workspacePath, agent: task.toAgent, goal: task.prompt,
                                  context: task.context, outputFormat: task.outputFormat,
                                  tier: task.tier, model: task.model, effort: task.effort, asWorker: true,
                                  origin: SessionOrigin(task, in: ProjectPath.canonical(workspacePath), parent: delegator(of: task)))
        } catch {
            // Swallowing this used to leave the task `.queued` forever, retried every second, with
            // nothing anywhere saying why.
            lastSpawnFailure = SpawnFailure(agent: task.toAgent, workspacePath: workspacePath, error: String(describing: error))
            NSLog("[linkC relay] dispatchTasks: task %@ could not spawn %@ — %@",
                  task.shortId, task.toAgent.displayName, String(describing: error))
            // A Crush or dsh launch that throws is a refusal Jacob must act on (no OpenRouter key, a project
            // crushrc or model override, an unreadable config, dsh not installed): retrying it every pass changes nothing,
            // so the task fails now, whether or not it names a model, and its delegator and Jacob are
            // told what to fix. It is never left queued for the hour the queue would hold it.
            if task.toAgent == .crush || task.toAgent == .dsh {
                let reason = String(describing: error)
                do {
                    try inboxStore.failTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
                    logTaskEnded(task, as: "failed", reason: reason)
                    notifications.post(title: Self.freeAgentRefusalTitle(for: task.toAgent), body: reason, project: workspacePath)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ Crush refusal — %@", task.shortId, String(describing: error))
                }
                return false
            }
            // A task that names its model fails with the launch's own error: starting the same
            // worker on every pass would only repeat it until the queue expires the task.
            if let model = task.model {
                let reason = "\(task.toAgent.displayName) could not start with model \(model): \(error)"
                do {
                    try inboxStore.failTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
                    logTaskEnded(task, as: "failed", reason: reason)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchTasks: task %@ launch failure — %@", task.shortId, String(describing: error))
                }
            }
        }
        return false
    }

    /// What `holdForLimit` did with a task.
    private enum HoldOutcome {
        /// The task waits for the limit to end.
        case held
        /// The limit outlasts the queue, so the task was failed and its delegator told.
        case failed
        /// The inbox lock was still contended after `relayLockTimeout`: the pass stops.
        case contended
    }

    /// Holds `task` back for a limit, and tells its delegator why it waits: the limit holding it, when
    /// it ends, and what is not limited. A limit that ends after the task would expire in the queue is
    /// no hold: the queue would end the task without a word, so it fails at once and its delegator is
    /// told when to delegate it again. `limit` is nil when no limit row holds it but its own session is
    /// rate-limited (`sessionId`), which has no end to name. A task is told again when the end it was
    /// told moves later. The mark is kept only after the notice reaches the inbox, so one that could
    /// not be written is tried again on the next pass.
    private func holdForLimit(
        _ task: TaskRecord, limit: AgentLimitStatus?, model: String?, sessionId: String? = nil,
        in workspace: String, inboxStore: InboxStore
    ) -> HoldOutcome {
        if let limit, limit.cooldownExpiresAt > (task.queuedAt ?? task.createdAt).addingTimeInterval(Self.queuedTaskExpiry) {
            return failTaskHeldPastExpiry(task, limit: limit, model: model, inboxStore: inboxStore)
        }
        let told = LimitHoldNotice(until: limit?.cooldownExpiresAt)
        let before = limitHoldNoticesSent[workspace]?[task.id]
        guard before != told else { return .held }
        let why: String
        if let limit, sessionId == nil {
            do {
                why = try MCPServer.limitRefusal(
                    agent: task.toAgent, limit: limit, model: model, readLists: modelLists,
                    settings: liveModelSettings(), inboxStore: inboxStore, lockTimeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return .contended }
                NSLog("[linkC relay] task %@ held — could not build its notice: %@", task.shortId, String(describing: error))
                return .held
            }
        } else if let limit {
            why = "\(task.toAgent.displayName) session \(sessionId ?? "") is rate-limited until "
                + "\(MCPServer.limitEndText(limit.cooldownExpiresAt)) (\(limit.reason))."
        } else {
            why = "\(task.toAgent.displayName) session \(sessionId ?? "") is rate-limited and has not recovered yet."
        }
        let body = "Task \(task.shortId) \(before == nil ? "waits" : "still waits"): \(why)"
        if enqueueDelegatorNotice(body, from: task.toAgent, to: task.fromAgent, taskId: task.id, inboxStore: inboxStore) {
            limitHoldNoticesSent[workspace, default: [:]][task.id] = told
        }
        return .held
    }

    /// Fails `task`, which a limit would hold past the time the queue expires it, and tells its delegator.
    private func failTaskHeldPastExpiry(
        _ task: TaskRecord, limit: AgentLimitStatus, model: String?, inboxStore: InboxStore
    ) -> HoldOutcome {
        let described: MCPServer.LimitDescription
        do {
            described = try MCPServer.limitDescription(
                agent: task.toAgent, limit: limit, model: model, readLists: modelLists,
                settings: liveModelSettings(), inboxStore: inboxStore, lockTimeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return .contended }
            NSLog("[linkC relay] task %@ held past its expiry — could not build its reason: %@", task.shortId, String(describing: error))
            return .held
        }
        let elsewhere = described.notLimited.map { "delegate it again then, or to: \($0)" } ?? "delegate it again then"
        let reason = "\(described.limit). That is after this task would expire in the queue; \(elsewhere).\(described.caveat)"
        do {
            try inboxStore.failTaskAndNotify(
                taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: Self.relayLockTimeout)
            logTaskEnded(task, as: "failed", reason: reason)
            return .failed
        } catch {
            if isRelayLockTimeout(error) { return .contended }
            NSLog("[linkC relay] dispatchTasks: task %@ held past its expiry — %@", task.shortId, String(describing: error))
            return .held
        }
    }

    // MARK: - Messages

    /// Returns `true` when the phase ended early because the inbox lock was still contended after
    /// `Self.relayLockTimeout` — the caller stops the tick there rather than logging per call.
    @discardableResult
    func dispatchMessages(workspacePath: String, inboxStore: InboxStore) -> Bool {
        guard workspaceExists(workspacePath) else { return false }
        let norm = ProjectPath.canonical(workspacePath)
        let pending: [PendingMessage]
        do {
            pending = try inboxStore.fetchPending(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] dispatchMessages: fetch pending — %@", String(describing: error))
            return false
        }
        // A notice stays marked "already told to the user" only while it is still queued here —
        // once it is delivered (below) or expires (a separate phase), evict it so a long-running
        // app does not keep one entry per notice ever seen stuck for its whole lifetime.
        relayWork.noteQueuedMessages(pending.contains { hasLiveTarget($0, in: norm, inboxStore: inboxStore) }, in: norm)
        let stillQueued = Set(pending.map(\.id))
        undeliveredNoticesReported[norm]?.formIntersection(stillQueued)
        if undeliveredNoticesReported[norm]?.isEmpty == true {
            undeliveredNoticesReported.removeValue(forKey: norm)
        }
        messagesHeldForPaste[norm]?.formIntersection(stillQueued)
        if messagesHeldForPaste[norm]?.isEmpty == true {
            messagesHeldForPaste.removeValue(forKey: norm)
        }
        forgetOpenCodeRefusals(in: norm, of: .message, keeping: stillQueued)

        guard !pending.isEmpty else { return false }

        // A verification owns this checkout until it finishes: injecting a brief now would let a
        // worker edit the tree the verdict is about to be measured against. Only a brief — the
        // legacy `.task` message row — needs to wait for that; a completion line, a cancel
        // notice, a peer note, or a model switch never touches the tree and must still reach
        // whoever is waiting on it while a run is in flight.
        let verificationInFlight = verificationHoldsCheckout(norm, rawPath: workspacePath)

        var groups: [String: (session: Session, messages: [PendingMessage])] = [:]
        var sessionOrder: [String] = []
        var loggedInjectionWait = false
        for message in pending where message.status == .queued {
            // Owned by forwardNoticesHome: a notice about a task from another project. Skip when
            // that phase could not finish, so it is never pasted here. A task that cannot be looked up
            // is skipped too: delivering the notice anyway could paste it into a session of the target
            // project, which did not ask.
            if Self.ownsForwardHome(message), let taskId = message.taskId {
                let record: TaskRecord?
                do {
                    record = try inboxStore.task(id: taskId, timeout: Self.relayLockTimeout)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchMessages: message %@ task lookup — %@; skipped this tick", message.id, String(describing: error))
                    continue
                }
                if let fromProject = record?.fromProject,
                   ProjectPath.canonical(fromProject) != norm {
                    continue
                }
            }

            if message.kind == .task, verificationInFlight { continue }

            if message.kind == .notice {
                do {
                    try inboxStore.markMessageDelivered(id: message.id, timeout: Self.relayLockTimeout)
                } catch {
                    if isRelayLockTimeout(error) { return true }
                    NSLog("[linkC relay] dispatchMessages: message %@ mark notice delivered — %@", message.id, String(describing: error))
                }
                continue
            }

            // A message for one worker goes there or nowhere: with that worker gone, it fails and the user is told.
            if let addressee = message.toSessionId,
               store.session(id: addressee).map({ $0.state == .ended || $0.cwd != norm }) ?? true {
                if failMessageForEndedWorker(message, addressee: addressee, workspacePath: norm, inboxStore: inboxStore) { return true }
                continue
            }

            let target: Session?
            do {
                target = try deliveryTarget(for: message, in: norm, inboxStore: inboxStore, caller: "dispatchMessages")
            } catch {
                // A contended lock is not "this task has no delegator": falling through would hand
                // the notice to a different session of the same kind. End the tick — the next one
                // routes it properly.
                return true
            }
            if target == nil {
                // Only a task brief is worth spawning an agent for. Every other message — a
                // completion line, a stuck notice, a peer note, a command — waits for a session to
                // exist instead, and the user is told when it has waited too long.
                guard message.kind == .task else {
                    noteUndeliveredNotice(message, workspacePath: norm, inboxStore: inboxStore)
                    continue
                }
                if let reason = liveModelSettings().disabledRefusal(for: message.toAgent) {
                    do {
                        try inboxStore.markMessageFailed(id: message.id, timeout: Self.relayLockTimeout)
                        lastSpawnFailure = SpawnFailure(agent: message.toAgent, workspacePath: workspacePath, error: reason)
                        announceOpenCodeRefusal(reason, notice: reason, from: message.toAgent, to: message.fromAgent,
                                                taskId: message.taskId, inboxStore: inboxStore)
                    } catch {
                        if isRelayLockTimeout(error) { return true }
                        NSLog("[linkC relay] dispatchMessages: message %@ disabled agent — %@", message.id, String(describing: error))
                    }
                    continue
                }
                let goal: String? = message.kind == .task ? message.prompt : nil
                if message.toAgent == .opencode || message.toAgent == .kilo {
                    let tier = defaultTier(for: message.toAgent)
                    let availability = message.toAgent == .kilo
                        ? kiloModelAvailability(in: workspacePath, tier: tier)
                        : openCodeModelAvailability(in: workspacePath, tier: tier)
                    switch availability {
                    case .checking:
                        continue
                    case .available:
                        break
                    case .refused(let reason):
                        // Waiting will not make the agent list the model: fail the message, and tell its sender.
                        do {
                            try inboxStore.markMessageFailed(id: message.id, timeout: Self.relayLockTimeout)
                        } catch {
                            if isRelayLockTimeout(error) { return true }
                            NSLog("[linkC relay] dispatchMessages: message %@ %@ refusal — %@",
                                  message.id, message.toAgent.rawValue, String(describing: error))
                            continue
                        }
                        lastSpawnFailure = SpawnFailure(agent: message.toAgent, workspacePath: workspacePath, error: reason)
                        announceOpenCodeRefusal(reason, notice: reason, from: message.toAgent, to: message.fromAgent,
                                                taskId: message.taskId, inboxStore: inboxStore)
                        continue
                    case .uncheckable(let reason):
                        reportOpenCodeSpawnRefusal(reason, from: message.fromAgent, taskId: message.taskId,
                                                   key: OpenCodeRefusalKey(workspace: norm, kind: .message, id: message.id),
                                                   workspacePath: workspacePath, inboxStore: inboxStore, agent: message.toAgent)
                        continue
                    }
                }
                do {
                    _ = try spawnTeammate(in: workspacePath, agent: message.toAgent, goal: goal, asWorker: true)
                } catch {
                    lastSpawnFailure = SpawnFailure(agent: message.toAgent, workspacePath: workspacePath, error: String(describing: error))
                    NSLog("[linkC relay] dispatchMessages: message %@ could not spawn %@ — %@",
                          message.id, message.toAgent.displayName, String(describing: error))
                    // A refused Crush or dsh launch does not mend by waiting: the brief fails, its sender is told
                    // what to fix, and so is Jacob.
                    if message.toAgent == .crush || message.toAgent == .dsh {
                        let reason = String(describing: error)
                        do {
                            try inboxStore.markMessageFailed(id: message.id, timeout: Self.relayLockTimeout)
                        } catch {
                            if isRelayLockTimeout(error) { return true }
                            NSLog("[linkC relay] dispatchMessages: message %@ Crush refusal — %@", message.id, String(describing: error))
                            continue
                        }
                        announceOpenCodeRefusal(reason, notice: reason, from: message.toAgent, to: message.fromAgent,
                                                taskId: message.taskId, inboxStore: inboxStore,
                                                title: Self.freeAgentRefusalTitle(for: message.toAgent))
                    }
                }
                continue
            }
            guard let session = target, isIdle(session.state) else {
                noteUndeliveredNotice(message, workspacePath: norm, inboxStore: inboxStore)
                continue
            }

            // A Remote Control run is reading this session's screen: the message waits for its result.
            guard !remoteControl.holds(session.id) else { continue }

            guard injectionGapElapsed(sessionId: session.id) else {
                if !loggedInjectionWait {
                    NSLog("[linkC relay] dispatchMessages: waiting for the injection gap")
                    loggedInjectionWait = true
                }
                continue
            }
            guard terminals.session(id: session.id)?.isRunning == true else {
                NSLog("[linkC relay] dispatchMessages: session %@ child exited — leaving queued", session.id)
                continue
            }
            if groups[session.id] == nil {
                sessionOrder.append(session.id)
                groups[session.id] = (session, [])
            }
            groups[session.id]?.messages.append(message)
        }

        // A batch of several lines goes out as one bracketed paste, as a task's brief does: to an agent that has not
        // negotiated paste each line would be submitted on its own (and Claude can swallow the Return). So a message
        // of several lines waits, queued, for a session that is ready for a paste (the paste wait). Checked before the
        // mark, so a held message stays queued and the next pass retries it, and the messages behind it wait too, so
        // none is delivered out of order. Two exceptions. A command is typed alone and means the same wherever it
        // stands, so it passes a held message. And the wait is bounded as a brief's is: once the session has been idle
        // for `pasteNegotiationTimeout` without turning paste on it never will, and the message goes out flattened to
        // one line (`oneLine`) instead, in its turn. What was batched ahead of a message that needs a paste goes at
        // once, and that message starts the next pass's batch.
        for sessionId in sessionOrder {
            guard let group = groups[sessionId] else { continue }
            // A terminal the user started the agent in may have gone back to its shell since the last sample:
            // the messages stay queued for as long as nothing runs there.
            guard agentRunsInTerminal(group.session, purpose: "a message") else { continue }
            // The user is at an adopted terminal: the text would land in their draft, so it waits.
            guard !userIsAtTerminal(of: group.session) else { continue }
            var batch: [PendingMessage] = []
            var texts: [String] = []  // what is typed for each message of `batch`: its prompt, or its one-line form
            var heldAhead = false
            for message in group.messages {
                let isCommand = message.kind == .command
                if heldAhead && !isCommand { continue }
                let standalone = isCommand || message.kind == .task
                if standalone && !batch.isEmpty { break }
                // Recheck before marking, since a prior group's store work can take time. The shell of an adopted
                // terminal outlives its agent, so its agent is looked at too (it says why in the log).
                guard terminals.session(id: sessionId)?.isRunning == true else {
                    NSLog("[linkC relay] dispatchMessages: session %@ child exited — leaving queued", sessionId)
                    break
                }
                guard agentRunsInTerminal(group.session, purpose: "a message") else { break }
                var text = message.prompt
                var flattened = false
                if (texts + [text]).joined(separator: "\n").contains("\n"), !pasteSettled(sessionId: sessionId) {
                    if !batch.isEmpty { break }
                    guard pasteWaitIsOver(for: group.session) else {
                        holdForPaste(message, session: group.session, workspacePath: norm, inboxStore: inboxStore)
                        heldAhead = true
                        continue
                    }
                    text = Self.oneLine(text)
                    flattened = true
                }
                do {
                    try inboxStore.markMessageDelivered(id: message.id, timeout: Self.relayLockTimeout)
                } catch {
                    if isRelayLockTimeout(error) {
                        // Earlier marks are durable: send that portion before ending the tick.
                        injectMessageBatch(batch, texts: texts, into: group.session)
                        return true
                    }
                    // Stop the batch here rather than skip to the next message: this one stays
                    // queued, and letting later messages in the group send ahead of it would
                    // deliver them out of order. It gets another chance next tick.
                    NSLog("[linkC relay] dispatchMessages: message %@ mark delivered — %@", message.id, String(describing: error))
                    break
                }
                if flattened {
                    NSLog("[linkC relay] dispatchMessages: message %@ sent as one line — %@ session %@ has been idle past %.0fs without accepting bracketed paste",
                          message.id, group.session.agentKind.displayName, sessionId, Self.pasteNegotiationTimeout)
                }
                batch.append(message)
                texts.append(text)
                if standalone { break }
            }
            injectMessageBatch(batch, texts: texts, into: group.session)
        }
        return false
    }

    /// Whether `session` has sat idle for `pasteNegotiationTimeout` without ever turning on bracketed paste: the
    /// point where a brief gives up on it (`dispatchTasks`), and a message held for paste is sent as one line.
    func pasteWaitIsOver(for session: Session) -> Bool {
        guard terminals.session(id: session.id)?.acceptsPaste == false else { return false }
        return now().timeIntervalSince(session.stateChangedAt) > Self.pasteNegotiationTimeout
    }

    /// `text` as one line: every run of newlines becomes a single space, and nothing else changes.
    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n+", with: " ", options: .regularExpression)
    }

    /// Keeps `message`, which is several lines, queued because `session` has not accepted bracketed paste yet. It
    /// is not failed for that: a completion or a note would be lost, and the session may negotiate paste at any time.
    /// It goes out as one line once the session has been idle for the paste wait. It is logged once, and, like any
    /// message that cannot land, the user is told once when it has waited five minutes: only a session that kept
    /// going busy again gets that far, as the paste wait is counted from when the session last went idle.
    private func holdForPaste(_ message: PendingMessage, session: Session, workspacePath: String, inboxStore: InboxStore) {
        let agent = session.agentKind.displayName
        if messagesHeldForPaste[workspacePath, default: []].insert(message.id).inserted {
            NSLog("[linkC relay] dispatchMessages: message %@ is several lines and %@ session %@ has not accepted bracketed paste — leaving queued",
                  message.id, agent, session.id)
        }
        noteUndeliveredNotice(
            message, workspacePath: workspacePath, inboxStore: inboxStore,
            reason: "A multi-line message has been waiting 5m. \(agent) has not turned on bracketed paste, so linkC cannot paste it.")
    }

    /// Fails `message`, addressed to `addressee`, which has ended or left the workspace, and tells the
    /// user. Returns `true` when the inbox lock timed out.
    private func failMessageForEndedWorker(_ message: PendingMessage, addressee: String, workspacePath: String, inboxStore: InboxStore) -> Bool {
        // A cancel's stop notice has nothing left to stop once its worker has ended, so the user is not told.
        var isMootStopNotice = false
        if message.kind == .completion, let taskId = message.taskId {
            do {
                isMootStopNotice = try inboxStore.task(id: taskId, timeout: Self.relayLockTimeout)?.state == .cancelled
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] dispatchMessages: message %@ task lookup — %@", message.id, String(describing: error))
            }
        }
        do {
            try inboxStore.markMessageFailed(id: message.id, timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return true }
            NSLog("[linkC relay] dispatchMessages: message %@ for ended session %@ — %@", message.id, addressee, String(describing: error))
            return false
        }
        NSLog("[linkC relay] dispatchMessages: message %@ failed — its %@ worker %@ ended before it was delivered",
              message.id, message.toAgent.displayName, addressee)
        guard !isMootStopNotice else { return false }
        notifications.post(
            title: "linkC: a message was not delivered",
            body: "The \(message.toAgent.displayName) worker it was for ended before it could be delivered.",
            project: workspacePath
        )
        return false
    }

    /// One queued task or message OpenCode was asked to start: the key a refusal is reported under.
    struct OpenCodeRefusalKey: Hashable {
        enum Kind { case task, message }
        let workspace: String
        let kind: Kind
        let id: String
    }

    static let openCodeRefusalTitle = "linkC: OpenCode could not start"
    static let kiloRefusalTitle = "linkC: Kilo could not start"
    static let crushRefusalTitle = "linkC: Crush could not start"
    static let dshRefusalTitle = "linkC: DeepSeek could not start"

    private static func freeAgentRefusalTitle(for agent: AgentKind) -> String {
        switch agent {
        case .kilo: return kiloRefusalTitle
        case .crush: return crushRefusalTitle
        case .dsh: return dshRefusalTitle
        default: return openCodeRefusalTitle
        }
    }

    /// Forgets the refusals reported in `workspace` for `kind` of item that are no longer queued, so a
    /// report stays marked only while its item waits.
    private func forgetOpenCodeRefusals(in workspace: String, of kind: OpenCodeRefusalKey.Kind, keeping queued: Set<String>) {
        func stillQueued(_ key: OpenCodeRefusalKey) -> Bool {
            key.workspace != workspace || key.kind != kind || queued.contains(key.id)
        }
        openCodeRefusalUsersTold = openCodeRefusalUsersTold.filter(stillQueued)
        openCodeRefusalNoticesSent = openCodeRefusalNoticesSent.filter(stillQueued)
    }

    /// Reports that a free-only agent could not be asked about `key`'s model: the user is told on the
    /// first pass, whether or not the sender's notice can be written, and the notice is tried on every
    /// pass until it lands, so it is never lost. The item stays queued, so every later pass meets it again.
    private func reportOpenCodeSpawnRefusal(
        _ reason: String, from delegator: AgentKind, taskId: String?, key: OpenCodeRefusalKey,
        workspacePath: String, inboxStore: InboxStore, agent: AgentKind = .opencode
    ) {
        if openCodeRefusalUsersTold.insert(key).inserted {
            // A "last known problem" marker only: whether to report is decided by `key`.
            lastSpawnFailure = SpawnFailure(agent: agent, workspacePath: workspacePath, error: reason)
            notifications.post(title: Self.freeAgentRefusalTitle(for: agent), body: reason, project: workspacePath)
        }
        guard !openCodeRefusalNoticesSent.contains(key) else { return }
        if enqueueDelegatorNotice(reason, from: agent, to: delegator, taskId: taskId, inboxStore: inboxStore) {
            openCodeRefusalNoticesSent.insert(key)
        }
    }

    /// Sends `notice` to `delegator` and tells the user `reason`, whether or not the notice could be written.
    private func announceOpenCodeRefusal(
        _ reason: String, notice: String, from sender: AgentKind, to delegator: AgentKind, taskId: String?,
        inboxStore: InboxStore, title: String? = nil
    ) {
        _ = enqueueDelegatorNotice(notice, from: sender, to: delegator, taskId: taskId, inboxStore: inboxStore)
        notifications.post(title: title ?? Self.freeAgentRefusalTitle(for: sender), body: reason, project: inboxStore.workspaceRoot)
    }

    /// Whether `notice` reached `delegator`'s inbox; a failure is logged.
    private func enqueueDelegatorNotice(
        _ notice: String, from sender: AgentKind, to delegator: AgentKind, taskId: String?, inboxStore: InboxStore
    ) -> Bool {
        do {
            _ = try inboxStore.enqueue(from: sender, to: delegator, kind: .notice, taskId: taskId, body: notice,
                                       timeout: Self.relayLockTimeout)
            return true
        } catch {
            NSLog("[linkC relay] notice to the delegator — %@", String(describing: error))
            return false
        }
    }

    /// Whether a queued message is something a tick can act on: a brief spawns an agent, and any
    /// other kind (a notice is marked delivered at once) needs a session of its target kind that
    /// can be typed into. A message carrying a `taskId` is delivered to its delegator session,
    /// so it routes delegator-first just as `dispatchMessages` does. One with no live target waits
    /// for one to be launched, and launching wakes the sweep, so it must not hold the fast cadence
    /// in the meantime. A session in `.error` (a usage limit; the cooldown can last hours) is no more
    /// able to take it than a missing one, and the sweep notices it leaving `.error` at any cadence.
    /// Nor is one whose process has exited, which the delivery itself leaves queued.
    private func hasLiveTarget(_ message: PendingMessage, in workspace: String, inboxStore: InboxStore) -> Bool {
        switch message.kind {
        case .task: return true
        case .notice: return false
        default:
            let target: Session?
            do {
                target = try deliveryTarget(for: message, in: workspace, inboxStore: inboxStore, caller: "hasLiveTarget")
            } catch {
                // A contended lock proves nothing about the target; keep the fast cadence to retry.
                return true
            }
            guard let target else { return false }
            return target.state != .error && terminals.session(id: target.id)?.isRunning == true
        }
    }

    /// The session a queued message goes to. A message about a task belongs to the session that
    /// delegated it — any other session of that kind is a different conversation — so that one is
    /// chosen while it lives in this workspace (`fromSessionId` comes from the caller's own
    /// `LINKC_SESSION`, so a delegator in another project must not pull this workspace's notice into
    /// that project's terminal). Otherwise, or once it is gone, the first live session of the target
    /// kind that linkC launched: a terminal the user started an agent in (`Session.adoptedTerminal`) is
    /// reached by its id or as a delegator, never as the first of its kind. Delivery and the sweep
    /// cadence both route through here so they cannot disagree about where a message is going. Throws
    /// only the relay lock timeout; any other lookup failure is logged and treated as "no delegator".
    func deliveryTarget(for message: PendingMessage, in workspace: String, inboxStore: InboxStore, caller: String) throws -> Session? {
        if let addressee = message.toSessionId {
            return store.sessions.first { $0.id == addressee && $0.state != .ended && $0.cwd == workspace }
        }
        if let taskId = message.taskId {
            let record: TaskRecord?
            do {
                record = try inboxStore.task(id: taskId, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { throw error }
                NSLog("[linkC relay] %@: message %@ delegator lookup — %@", caller, message.id, String(describing: error))
                record = nil
            }
            let delegatorEnded = orphanedDelegations[workspace]?.contains(taskId) == true
            if !delegatorEnded, let delegatorId = record?.fromSessionId,
               let delegator = store.sessions.first(where: { $0.id == delegatorId && $0.state != .ended && $0.cwd == workspace }) {
                return delegator
            }
            if record == nil {
                let pointer: SentTask?
                do {
                    pointer = try inboxStore.sentTask(matching: taskId, timeout: Self.relayLockTimeout)
                } catch {
                    if isRelayLockTimeout(error) { throw error }
                    NSLog("[linkC relay] %@: message %@ sent-task lookup — %@", caller, message.id, String(describing: error))
                    pointer = nil
                }
                if !delegatorEnded, let sessionId = pointer?.fromSessionId,
                   let session = store.sessions.first(where: { $0.id == sessionId && $0.state != .ended && $0.cwd == workspace }) {
                    return session
                }
            }
        }
        return store.sessions.first {
            $0.cwd == workspace && $0.agentKind == message.toAgent && $0.state != .ended && !$0.adoptedTerminal
        }
    }

    /// Types `texts`, one for each of `messages`, into `session` as one injection.
    private func injectMessageBatch(_ messages: [PendingMessage], texts: [String], into session: Session) {
        guard !messages.isEmpty else { return }
        terminals.sendInput(sessionId: session.id, text: texts.joined(separator: "\n"))
        recordInjection(sessionId: session.id, texts: texts, startsWork: true)
        // Commands and legacy briefs are always singleton batches.
        if let message = messages.first, message.kind == .command, message.prompt.hasPrefix("/model ") {
            let id = String(message.prompt.dropFirst("/model ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            store.updateModel(id: session.id, model: id.isEmpty ? nil : id,
                              modelTier: tier(forModel: id, agent: session.agentKind))
        }
        if messages.first?.kind == .task { store.updateState(id: session.id, to: .working) }
    }

    // MARK: - Verification

    /// Settles gating/reported tasks that need no verification run (a gate with no verification,
    /// a reported failure, a report missing its required sha, or an unverified report), and
    /// collects the rest — the ones that DO need a run — into `runnable`. Shared by
    /// `settleResolvableTasks`, an early pass `processPendingMessages` runs ahead of
    /// `expireTasks`, and `launchVerifications` itself, which reuses it to actually start a run.
    /// Returns `stopped: true` when the inbox lock was still contended after
    /// `Self.relayLockTimeout` — the caller stops the tick there rather than logging per call.
    private func resolveGatingAndReportedTasks(
        workspacePath: String, inboxStore: InboxStore
    ) -> (stopped: Bool, runnable: [(task: TaskRecord, run: VerificationRun)]) {
        guard workspaceExists(workspacePath) else { return (false, []) }
        let open: [TaskRecord]
        do {
            open = try inboxStore.openTasks(timeout: Self.relayLockTimeout)
        } catch {
            if isRelayLockTimeout(error) { return (true, []) }
            NSLog("[linkC relay] launchVerifications: open tasks — %@", String(describing: error))
            return (false, [])
        }
        relayWork.noteOpenTasks(!open.isEmpty, in: workspacePath)

        // Each task's run is decided where the task is classified, below: gating decides gate
        // vs. cancel-with-no-verification, reported decides verify vs. settle. A store error
        // while settling a task here is logged, and the task is left for the next tick.
        var runnable: [(task: TaskRecord, run: VerificationRun)] = []
        for task in open where task.state == .gating || task.state == .reported {
            do {
                if task.state == .gating {
                    if let verification = task.verification {
                        runnable.append((task, .gate(verification)))
                    } else {
                        // Only a hand-edited inbox holds this. Cancel it so it cannot block the workspace.
                        let reason = "gate failed: task has no verification"
                        try inboxStore.resolveGateAndNotify(
                            taskId: task.id, verdict: .notRun(reason: reason),
                            notifyBody: "cancelled — \(reason)", timeout: Self.relayLockTimeout
                        )
                        logTaskEnded(task, as: "cancelled", reason: reason)
                    }
                } else if let verification = task.verification {
                    if task.report?.status != "done" {
                        try settle(task, reason: "worker reported failure", inboxStore: inboxStore, timeout: Self.relayLockTimeout)
                    } else if let sha = task.report?.sha {
                        runnable.append((task, .verify(verification, sha: sha)))
                    } else {
                        try settle(task, reason: "report is missing its sha", inboxStore: inboxStore, timeout: Self.relayLockTimeout)
                    }
                } else {
                    let line = task.report?.status == "done" ? "done (unverified)" : "failed — worker reported failure"
                    try inboxStore.acceptUnverifiedAndNotify(taskId: task.id, notifyBody: line, timeout: Self.relayLockTimeout)
                }
            } catch {
                if isRelayLockTimeout(error) { return (true, runnable) }
                NSLog("[linkC relay] launchVerifications: task %@ settle — %@", task.shortId, String(describing: error))
            }
        }
        return (false, runnable)
    }

    /// Settles every gating/reported task that needs no verification run — nothing else. Run
    /// ahead of `expireTasks`: without this, a task whose 4h lease (or 60m gate/queue budget)
    /// happened to lapse in exactly the tick that would have settled it got expired instead, with
    /// a generic "lease lapsed" reason burying the worker's own report. Tasks that genuinely need
    /// a run are left for `launchVerifications`, whose own in-flight guard in `expireTasks`
    /// already protects a run actually started this tick.
    /// Returns `true` when the phase ended early because the inbox lock was still contended after
    /// `Self.relayLockTimeout`.
    @discardableResult
    func settleResolvableTasks(workspacePath: String, inboxStore: InboxStore) -> Bool {
        resolveGatingAndReportedTasks(workspacePath: workspacePath, inboxStore: inboxStore).stopped
    }

    /// Settles what needs no run (reports, and a gating task with nothing to gate), then starts the wait of the
    /// oldest task in this workspace that does. A wait polls the repository's lock off the main actor, as
    /// often as `linkc exclusive` does, and takes the workspace's slot (see `beginVerification`) only once
    /// it holds the lock: a workspace whose repository is busy goes on delivering and expiring. At most one
    /// run per workspace, and at most `maxConcurrentVerifications` runs overall; waits are not counted.
    /// Returns `true` when the phase ended early because the inbox lock was still contended after
    /// `Self.relayLockTimeout` — the caller stops the tick there rather than logging per call.
    @discardableResult
    func launchVerifications(workspacePath: String, inboxStore: InboxStore) -> Bool {
        let norm = ProjectPath.canonical(workspacePath)
        guard workspaceExists(workspacePath) else {
            stopVerificationWait(in: norm)
            return false
        }
        let resolved = resolveGatingAndReportedTasks(workspacePath: workspacePath, inboxStore: inboxStore)
        if resolved.stopped { return true }

        // A task that was settled, cancelled or expired since the wait began is not waited for any more.
        if let waiter = verificationWaiters[norm], !resolved.runnable.contains(where: { $0.task.id == waiter.taskId }) {
            stopVerificationWait(in: norm)
        }
        if noteWhoHoldsTheRepository(for: resolved.runnable.map(\.task), in: norm, inboxStore: inboxStore) { return true }

        guard verificationWaiters[norm] == nil, verificationsInFlight[norm] == nil,
              verificationsInFlight.count < Self.maxConcurrentVerifications,
              let (next, run) = resolved.runnable.min(by: { $0.task.createdAt < $1.task.createdAt }) else { return false }
        waitForRepository(of: next, run: run, in: norm)
        return false
    }

    /// Starts the background attempt that waits for `task`'s repository and then runs its verification.
    private func waitForRepository(of task: TaskRecord, run: VerificationRun, in norm: String) {
        let id = UUID()
        let verifier = self.verifier
        let workspace = URL(fileURLWithPath: norm)
        let progress = VerificationProgress(
            repositoryHeld: { [weak self] holder in
                Task { @MainActor in self?.verificationWaitFoundHeld(id: id, workspacePath: norm, by: holder) }
            },
            mayStart: { [weak self] in
                // A coordinator that is gone has no one to run a verification for.
                guard let self else { return .stop }
                return await self.beginVerification(id: id, of: task, workspacePath: norm)
            })
        let attempt = Task { [weak self] in
            let result: VerificationAttempt
            switch run {
            case .gate(let verification):
                result = await verifier.gate(verification, in: workspace, progress: progress)
            case .verify(let verification, let sha):
                result = await verifier.verify(verification, sha: sha, in: workspace, progress: progress)
            }
            switch result {
            case .finished(let verdict):
                // A verdict that came without a run (the lock could not be taken) ends the wait too.
                self?.verificationWaitStopped(id: id, workspacePath: norm)
                self?.finishVerification(of: task, verdict: verdict, workspacePath: norm)
            case .stopped:
                self?.verificationWaitStopped(id: id, workspacePath: norm)
            }
        }
        verificationWaiters[norm] = VerificationWaiter(id: id, taskId: task.id, attempt: attempt)
    }

    /// The wait `id` holds the repository's lock and asks to start. It starts if it is still wanted and there is
    /// room for another run; the workspace's slot is taken here, in the one main-actor step that checks both.
    /// `.stop` when nobody wants the wait any more: it is not the workspace's wait, or its task is not
    /// gating or reported any more (cancelled from another process, expired since the last sweep). `.notNow`
    /// when there is no room, or the task cannot be read right now; a wait that is refused has looked at the
    /// lock and owns nothing, so briefs for its workspace are not held back for as long as the cap is full.
    func beginVerification(id: UUID, of task: TaskRecord, workspacePath: String) -> VerificationStart {
        let norm = ProjectPath.canonical(workspacePath)
        guard var waiter = verificationWaiters[norm], waiter.id == id else { return .stop }
        func notNow() -> VerificationStart {
            waiter.looked = true
            verificationWaiters[norm] = waiter
            return .notNow
        }
        guard verificationsInFlight[norm] == nil,
              verificationsInFlight.count < Self.maxConcurrentVerifications else { return notNow() }
        do {
            // The row as it is now: the one the wait was made for may have ended since.
            let current = try InboxStore(workspaceRoot: norm).task(id: task.id, timeout: Self.relayLockTimeout)
            guard let state = current?.state, state == .gating || state == .reported else { return .stop }
        } catch {
            if isRelayLockTimeout(error) { return notNow() }
            NSLog("[linkC relay] task %@ could not be read before its verification started — %@", task.shortId, String(describing: error))
            return .stop
        }
        verificationWaiters.removeValue(forKey: norm)
        verificationsInFlight[norm] = task.id
        return .start
    }

    /// The wait `id` found its repository held, by `holder` once the lock file names one. The task's note is
    /// written by the next sweep.
    func verificationWaitFoundHeld(id: UUID, workspacePath: String, by holder: String?) {
        let norm = ProjectPath.canonical(workspacePath)
        guard var waiter = verificationWaiters[norm], waiter.id == id else { return }
        waiter.looked = true
        if let holder { waiter.heldBy = holder }
        verificationWaiters[norm] = waiter
    }

    /// True while a verification owns this workspace's checkout, or is about to: it runs, or its wait has not
    /// yet had its first look at the lock (a repository that is free is taken within moments, and a brief
    /// delivered in between would be the first thing the run finds changed). A wait that found the repository
    /// held owns nothing.
    func verificationHoldsCheckout(_ norm: String, rawPath: String) -> Bool {
        verificationsInFlight[norm] != nil || verificationsInFlight[rawPath] != nil
            || verificationWaiters[norm]?.looked == false
    }

    /// The wait `id` ended without running anything.
    func verificationWaitStopped(id: UUID, workspacePath: String) {
        let norm = ProjectPath.canonical(workspacePath)
        if verificationWaiters[norm]?.id == id { verificationWaiters.removeValue(forKey: norm) }
    }

    private func stopVerificationWait(in norm: String) {
        verificationWaiters.removeValue(forKey: norm)?.attempt.cancel()
    }

    /// Ends the waits of every workspace not in `watched`: nothing is going to look at their tasks again.
    func stopVerificationWaits(except watched: Set<String>) {
        for norm in verificationWaiters.keys where !watched.contains(norm) { stopVerificationWait(in: norm) }
    }

    /// Makes each task's note say what its wait says: who holds the repository while it waits, nothing once
    /// it runs, and nothing for a task that waits for no one. Written only when it differs from the row, so a
    /// long wait costs one write. Returns true when the inbox lock was contended.
    private func noteWhoHoldsTheRepository(for tasks: [TaskRecord], in norm: String, inboxStore: InboxStore) -> Bool {
        for task in tasks {
            let wanted = verificationWaiters[norm].flatMap { $0.taskId == task.id ? $0.heldBy : nil }
            guard task.verificationHeldBy != wanted else { continue }
            if let wanted {
                NSLog("[linkC relay] task %@ waits to be verified — the repository is held by %@", task.shortId, wanted)
            }
            do {
                try inboxStore.setVerificationHeldBy(taskId: task.id, wanted, timeout: Self.relayLockTimeout)
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] task %@ could not be marked as waiting for the repository — %@", task.shortId, String(describing: error))
            }
        }
        return false
    }

    private func settle(_ task: TaskRecord, reason: String, inboxStore: InboxStore, timeout: TimeInterval = 5.0) throws {
        try inboxStore.adjudicateAndNotify(taskId: task.id, verdict: .notRun(reason: reason), notifyBody: "failed — \(reason)", timeout: timeout)
    }

    /// Records the verdict and sends the delegator its outcome message. A task that ended while its run
    /// was in flight rejects the transition; the verdict is logged and dropped.
    func finishVerification(of task: TaskRecord, verdict: Verdict, workspacePath: String) {
        let norm = ProjectPath.canonical(workspacePath)
        // Only this task's own slot: a verdict that came without a run (the lock could not be taken) never
        // had one, and the slot may be another task's by now.
        defer { if verificationsInFlight[norm] == task.id { verificationsInFlight.removeValue(forKey: norm) } }
        guard workspaceExists(norm) else {
            NSLog("[linkC relay] finishVerification: task %@ workspace is gone; verdict dropped", task.shortId)
            return
        }
        let inboxStore = InboxStore(workspaceRoot: norm)
        do {
            if task.state == .gating {
                // `AppCoordinator` is @MainActor: the store's default 5s timeout would block the
                // whole UI on a contended lock, the same reason every other relay call already
                // passes this shorter budget.
                try inboxStore.resolveGate(taskId: task.id, verdict: verdict, timeout: Self.relayLockTimeout)
                if !verdict.passed {
                    try echo("cancelled — \(verdict.reason ?? "gate failed")", for: task, inboxStore: inboxStore)
                }
            } else {
                try inboxStore.adjudicate(taskId: task.id, verdict: verdict, timeout: Self.relayLockTimeout)
                let line: String
                if verdict.passed {
                    if let sha = verdict.sha {
                        line = "done — verified at \(VerificationRunner.short(sha))"
                    } else {
                        // Only a verifier that passes without ever reporting a sha reaches this —
                        // rendering "" would silently claim a commit that doesn't exist.
                        NSLog("[linkC relay] finishVerification: task %@ passed with no sha", task.shortId)
                        line = "done — verified (no sha)"
                    }
                } else {
                    line = "failed — \(verdict.reason ?? "verification failed")"
                }
                try echo(line, for: task, inboxStore: inboxStore)
            }
        } catch {
            NSLog("[linkC relay] finishVerification: task %@ verdict dropped — %@", task.shortId, String(describing: error))
        }
    }

    // MARK: - Turn end

    /// For each open task assigned to `sessionId`, the first turn that ends without a report types one line into
    /// the worker, the way a task is delivered (`UnreportedTurnEnd.nudge`); the next one sends the delegator one
    /// short line with the commits made since the task started. A nudge that is not typed, or is typed but not
    /// recorded, tells the delegator at once instead: nothing would try it again. Once per task each. Acts only
    /// while the session is idle: one Stop can reach here twice (`checkLimitsAndReroute` calls this when a held
    /// reroute's banner has gone, then `handle` does), and the nudge the first call typed sets the worker going.
    /// Reads no terminal output. Returns the number of tasks nudged or told.
    /// A task whose reroute is held back for a limit match is skipped: it is about to move, and the
    /// line would be stale by the time the delegator reads it. `checkLimitsAndReroute` sends it if
    /// the banner leaves the screen and the task stays. A task a limit keeps with its worker (one
    /// that names its model) is skipped too: its delegator was already told why it stopped.
    /// A session waiting for work it handed on, to workers or to subagents of its own, has not stopped short: each
    /// report starts its next turn. It is left alone here, and `settleWaitedTurnEnds` looks at it again.
    @discardableResult
    public func relayTurnEnd(sessionId: String, workspacePath: String) -> Int {
        relayTurnEnd(sessionId: sessionId, workspacePath: workspacePath,
                     inboxStore: InboxStore(workspaceRoot: ProjectPath.canonical(workspacePath)))
    }

    /// `relayTurnEnd` with the inbox it reads and writes given, so a test can make a write fail.
    @discardableResult
    func relayTurnEnd(sessionId: String, workspacePath: String, inboxStore: InboxStore) -> Int {
        guard let session = store.session(id: sessionId), session.agentKind != .shell, isIdle(session.state) else { return 0 }
        let norm = ProjectPath.canonical(workspacePath)
        let open: [TaskRecord]
        do {
            open = try inboxStore.openTasks(for: session.agentKind)
        } catch {
            NSLog("[linkC relay] relayTurnEnd: open tasks — %@", String(describing: error))
            return 0
        }
        if open.contains(where: { $0.assigneeSessionId == sessionId && UnreportedTurnEnd.step(for: $0) != .nothing }),
           isWaitingOnOthers(session, inboxStore: inboxStore) {
            waitedTurnEnds[sessionId] = now()
            return 0
        }
        waitedTurnEnds[sessionId] = nil

        var nudged = 0
        var notified = 0
        for task in open where task.assigneeSessionId == sessionId
            && limitHolds[sessionId]?.taskId != task.id
            && limitHeldTasks[sessionId] != task.id {
            let reason: UnreportedTurnEnd.Reason
            switch UnreportedTurnEnd.step(for: task) {
            case .nothing:
                continue
            case .nudgeWorker:
                switch nudge(task, in: session, inboxStore: inboxStore) {
                case .recorded:
                    nudged += 1
                    continue
                case .held(let why):
                    reason = .nudgeHeld(why)
                case .notRecorded(let error):
                    reason = .nudgeNotRecorded(error)
                }
            case .tellDelegator:
                reason = .silentAfterNudge
            }
            do {
                try echo(
                    UnreportedTurnEnd.delegatorLine(
                        worker: session.agentKind, task: task, commits: commitSummary(for: task, in: session), reason: reason),
                    for: task,
                    inboxStore: inboxStore
                )
                try inboxStore.markUnreportedTurnEndNotified(taskId: task.id)
                notified += 1
            } catch {
                NSLog("[linkC relay] relayTurnEnd: task %@ — %@", task.shortId, String(describing: error))
            }
        }
        if notified > 0 {
            if !worksForAnother(session) {
                notifications.post(
                    title: "linkC: \(session.agentKind.displayName) turn ended",
                    body: "\(notified) task(s) still open without a report; \(open.first?.fromAgent.displayName ?? "the delegator") was told.",
                    project: norm
                )
            }
            processPendingMessages(workspacePath: norm)
        }
        return nudged + notified
    }

    /// How long after the last work it handed on ended a session may sit idle, its own task still open: the report
    /// that sets it going again is typed within seconds.
    static let waitedTurnEndGrace: TimeInterval = 2 * 60

    /// Whether `session` runs subagents, or has a task out with another session here, in a git worktree or in
    /// another project.
    private func isWaitingOnOthers(_ session: Session, inboxStore: InboxStore) -> Bool {
        if (usageTracker?.runningSubagents(session.id, now: now()) ?? 0) > 0 { return true }
        do {
            let inbox = try inboxStore.load(timeout: Self.relayLockTimeout)
            return inbox.tasks.contains { $0.state.isOpen && $0.fromSessionId == session.id }
                || inbox.sentTasks.contains { $0.isAwaited && $0.fromSessionId == session.id }
        } catch {
            // Not known is not "nothing out": `settleWaitedTurnEnds` asks again on the next pass.
            LogOnce.shared.say("turn end: what session \(session.id) handed on could not be read, so it is asked again — \(error)")
            return true
        }
    }

    /// Looks again at the sessions in `waitedTurnEnds`. One that has sat idle for `waitedTurnEndGrace` with nothing
    /// out any more did not take up its work again, and is treated as any turn that ended without a report. Without
    /// this nobody would hear of it: no other turn of its ends. Only a new turn, which ends by itself, takes a
    /// session off the list; one that is starting, held at a prompt or stopped at a limit is looked at once it is idle.
    func settleWaitedTurnEnds(workspacePath: String, inboxStore: InboxStore) {
        for (id, seen) in waitedTurnEnds {
            guard let session = store.session(id: id), session.state != .ended, session.state != .working else {
                waitedTurnEnds[id] = nil
                continue
            }
            guard session.cwd == ProjectPath.canonical(workspacePath), isIdle(session.state) else { continue }
            if isWaitingOnOthers(session, inboxStore: inboxStore) {
                waitedTurnEnds[id] = now()
            } else if now().timeIntervalSince(max(seen, session.stateChangedAt)) > Self.waitedTurnEndGrace {
                relayTurnEnd(sessionId: id, workspacePath: workspacePath, inboxStore: inboxStore)
            }
        }
    }

    private enum NudgeOutcome {
        case recorded
        /// Not typed, for this reason.
        case held(String)
        /// Typed, but the inbox did not record it.
        case notRecorded(String)
    }

    /// Types the nudge into the worker's session, under the same rules as a delivery: never while nothing runs in
    /// an adopted terminal, the user is at it, or a Remote Control run reads it.
    private func nudge(_ task: TaskRecord, in session: Session, inboxStore: InboxStore) -> NudgeOutcome {
        let purpose = "the turn-end nudge for task \(task.shortId)"
        guard agentRunsInTerminal(session, purpose: purpose) else { return .held("no agent runs in its terminal") }
        if userIsAtTerminal(of: session) { return .held("the user is at its terminal") }
        if remoteControl.holds(session.id) { return .held("a Remote Control run is reading its terminal") }
        guard typeWork(UnreportedTurnEnd.nudge(for: task), into: session.id) else {
            return .held("the line never reached its terminal")
        }
        do {
            try inboxStore.markUnreportedTurnEndNudged(taskId: task.id, at: now())
        } catch {
            NSLog("[linkC relay] relayTurnEnd: task %@ was nudged but the nudge was NOT recorded; telling the delegator now — %@",
                  task.shortId, String(describing: error))
            return .notRecorded(error.localizedDescription)
        }
        return .recorded
    }

    /// The commits made in the worker's folder since its task started (since delivery for one never started).
    private func commitSummary(for task: TaskRecord, in session: Session) -> String {
        let result: Result<CommitLog, any Error>
        if let since = task.startedAt ?? task.deliveredAt {
            result = Result {
                try git.recentCommits(since: since, limit: UnreportedTurnEnd.commitsListed, in: URL(fileURLWithPath: session.cwd))
            }
        } else {
            result = .failure(LinkCError.process("the task has no start or delivery time"))
        }
        if case .failure(let error) = result {
            NSLog("[linkC relay] relayTurnEnd: task %@ commits — %@", task.shortId, String(describing: error))
        }
        return UnreportedTurnEnd.commitSummary(result, folder: session.cwd)
    }

    // MARK: - Handoff goal

    /// Explicit goal → newest open task's brief → blackboard goal → nil. Never reads messages. The goal
    /// is a task's prompt; the `context` and `outputFormat` its sender gave come with it, so the memo keeps
    /// them. For an explicit goal they are the caller's, who names them with the goal; the newest task's
    /// are its own; a blackboard goal has none.
    func resolveHandoffGoal(
        workspacePath: String, explicit: String?, context: String? = nil, outputFormat: String? = nil
    ) -> (goal: String, context: String?, outputFormat: String?)? {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return (explicit, context, outputFormat)
        }
        let norm = ProjectPath.canonical(workspacePath)
        do {
            if let newest = try InboxStore(workspaceRoot: norm).openTasks().last {
                return (newest.prompt, newest.context, newest.outputFormat)
            }
        } catch {
            NSLog("[linkC relay] resolveHandoffGoal: open tasks — %@", String(describing: error))
        }
        do {
            let board = try BlackboardStore(workspaceRoot: norm).load(timeout: 0.5)
            if let goal = board.activeAgents.last?.goal, !goal.isEmpty, goal != "(idle)" {
                return (goal, nil, nil)
            }
        } catch {
            NSLog("[linkC relay] resolveHandoffGoal: blackboard — %@", String(describing: error))
        }
        return nil
    }

    // MARK: - Limits and reroute

    /// Detects a provider limit in `sessionId`'s recent output (the one place terminal text is read,
    /// and only for pattern matching). Records the cooldown, tells the delegator via a `.notice`,
    /// cancels the current task, and creates a hop+1 copy for the best available peer (max 2 hops).
    ///
    /// `screen` is the caller's read of the session's screen, for a sweep that has already taken
    /// one; without it the screen is read here.
    @discardableResult
    public func checkLimitsAndReroute(for sessionId: String, screen: ScreenSnapshot? = nil) -> Bool {
        guard let session = store.session(id: sessionId) else { return false }
        guard session.agentKind != .shell, session.state != .ended else { return false }
        // A session already tripped by a previous reroute or breaker is left alone: its buffer
        // still holds the limit text, so re-processing it every tick would loop forever.
        guard session.state != .error else { return false }

        let norm = session.cwd
        let screen = screen ?? terminals.session(id: sessionId)?.screenSnapshot() ?? .none
        // The rules cost far more than comparing what they would read. A session at its prompt
        // shows the same screen for minutes, and the answer for it was already given. A reroute held
        // back is looked at on every tick instead: it ends by the clock or by the worker going quiet,
        // and neither shows on the screen.
        let injected = recentlyInjectedTexts(sessionId: sessionId)
        let held = limitHolds[sessionId]
        // Claude's own status-line figures outrank its screen. A banner can reach the screen a moment
        // before the figures say so, so the same screen is read again once a window is spent. Only that:
        // a reading that refuted a match and then goes stale must not make the same old line, still on
        // an unchanged screen, a limit an hour later.
        let statusLine = session.agentKind == .claude ? ClaudeLimitEvidence.of(claudeUsage, now: now()) : .noEvidence
        var windowSpent = false
        if case .atLimit = statusLine { windowSpent = true }
        let scan = LimitScan(screen: screen.fingerprint, agent: session.agentKind, injected: injected, windowSpent: windowSpent)
        guard held != nil || limitScans[sessionId] != scan else { return false }
        limitScans[sessionId] = scan
        let recentOutput = screen.recentOutput(lines: 50)
        // Everything linkC has typed into this session is excluded: a brief or notice can quote a
        // limit phrase, and the CLI echoing that back is not the agent hitting a limit. Suppressed
        // by content, once per injected entry, with no time bound and no framing requirement — an
        // unframed injection (a legacy v1 message with no `kind`) is guarded exactly like a framed
        // one — so a real banner that repeats a phrase an older brief quoted still matches (see
        // `LimitDetector.withoutInjected`).
        var detected = limitDetection(recentOutput, session.agentKind, injected)
        if let found = detected, statusLine == .underLimit {
            // Not Claude's own banner: the agent quoted someone else's error, such as another CLI's
            // tool output. A current status-line reading with no window spent says Claude is not
            // limited, so the match is handled as no match at all.
            LogOnce.shared.say("session \(sessionId) shows Claude's limit rule '\(found.matchedPattern)' on screen, but its current status-line reading has no window at its limit; not a limit")
            detected = nil
        }
        guard let match = detected else {
            // The banner is gone, so the reroute it was held back for is no longer wanted. A turn that
            // ended in the meantime was not reported while the hold lasted. Opening the worker's tab
            // moves a finished session to ready, which is still a turn that is over.
            if limitHolds.removeValue(forKey: sessionId) != nil,
               [.finished, .ready, .waitingIdle].contains(session.state) {
                relayTurnEnd(sessionId: sessionId, workspacePath: norm)
            }
            return false
        }

        // The conversation a restarted agent drew again: its banner is an old one, now and once the next turn runs.
        if redrawn.contains(sessionId) {
            if let line = match.bannerText.split(whereSeparator: \.isNewline).first {
                ignoreRedrawn(String(line), sessionId: sessionId)
            }
            return false
        }

        // A stale banner must not re-arm a limit forever: once a cooldown expires and the session
        // returns to `.ready`, the exact same old banner can still sit in the last 50 lines of an
        // idle terminal. Signature the recent output this match came from; a later detection with
        // the SAME signature for this session is that identical old banner, not new evidence — no
        // record, no reroute. Only output that actually changed (the agent printed something
        // since) can count as a fresh hit. A reroute already held back was matched from a fresh hit.
        let outputSignature = String(recentOutput.hashValue)
        if held == nil {
            guard limitSignatures[sessionId] != outputSignature else { return false }
            limitSignatures[sessionId] = outputSignature
        }

        let inboxStore = InboxStore(workspaceRoot: norm)
        // Current task: newest open task assigned to this exact session.
        let assigned: [TaskRecord]
        do {
            assigned = try inboxStore.openTasks(for: session.agentKind)
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: open tasks — %@", String(describing: error))
            assigned = []
        }
        let currentTask = assigned
            .filter { $0.assigneeSessionId == sessionId && ($0.state == .delivered || $0.state == .started) }
            .last

        // The agent is out of quota from the moment its limit is matched, whether or not its worker
        // is done: recording it now sends new delegations elsewhere while the reroute is held back.
        let tickNow = now()
        if held == nil {
            recordLimit(of: session, match: match, at: tickNow, inboxStore: inboxStore)
        }

        // A busy worker keeps its task for now: the peer would start in a checkout the worker is
        // still using. The reroute goes ahead once the worker is quiet, or after `limitHoldCap`.
        let holdForTask = held.flatMap { $0.taskId == currentTask?.id ? $0 : nil }
        if session.agentKind != .freebuff,
           let currentTask, let busy = activity(of: session, screen: screen),
           holdBack(match, task: currentTask, of: session, busy: busy, since: holdForTask, at: tickNow, inboxStore: inboxStore) {
            return false
        }
        limitHolds[sessionId] = nil

        // A task that names its model is never moved: the model means nothing to another agent. Nor is a
        // manager's: its workers report to its session, and it holds the plan. It
        // stays with its session until the limit ends, and its delegator is told now.
        if let currentTask, let why = Self.staysAtLimit(currentTask, with: session) {
            tellDelegatorTaskStays(currentTask, because: why, of: session, inboxStore: inboxStore)
            limitHeldTasks[session.id] = currentTask.id
            stopAtLimit(session)
            return true
        }

        if currentTask == nil { tellOfLimitedFollowUp(session, inboxStore: inboxStore) }

        // Tell the delegator (notice: shown in inbox/dashboard, never injected). Sent when the
        // breaker trips or once the current task has actually been cancelled — never for a task
        // that finished under us.
        let tellDelegator: () -> Void = {
            guard let currentTask, currentTask.fromAgent != session.agentKind else { return }
            // The live, user-editable model settings — not `AgentModelCatalog`, whose hardcoded
            // list goes stale the moment a provider renames or retires a model (it still listed
            // "Claude 3.5 Sonnet" and "GPT-4o" long after those model ids stopped resolving).
            // `.light` is each agent's cheapest configured tier — the same one a real reroute
            // would actually fall back to.
            let fallbackNotice: String
            if session.agentKind == .cursor || session.agentKind == .freebuff {
                fallbackNotice = ""
            } else {
                let fallback = self.resolvedModel(for: session.agentKind, tier: .light) ?? "fallback"
                fallbackNotice = " Free fallback model '\(fallback)' is available."
            }
            do {
                _ = try inboxStore.enqueue(
                    from: session.agentKind, to: currentTask.fromAgent, kind: .notice, taskId: currentTask.id,
                    body: "\(session.agentKind.displayName) reached usage limit: '\(match.matchedPattern)'.\(fallbackNotice) Task \(currentTask.shortId) paused."
                )
            } catch {
                NSLog("[linkC relay] checkLimitsAndReroute: task %@ notice — %@", currentTask.shortId, String(describing: error))
            }
            self.notifications.post(
                title: "linkC: \(session.agentKind.displayName) Rate Limited",
                body: "\(session.agentKind.displayName) reached usage limit: '\(match.matchedPattern)'.\(fallbackNotice)",
                project: session.cwd
            )
        }

        // Candidates: installed, not limited for this task's tier model, not this agent; prefer ones already active here.
        let supportedPeers: [AgentKind] = [.claude, .codex, .agy, .cursor, .grok, .opencode, .kilo]
        var candidates = supportedPeers.filter { candidate in
            guard !candidate.isLongTaskOnly else { return false }
            guard liveModelSettings().isEnabled(candidate) else { return false }
            guard candidate != session.agentKind && candidate != currentTask?.fromAgent else { return false }
            do {
                let peerModel = currentTask?.tier.flatMap { resolvedModel(for: candidate, tier: $0) }
                guard try inboxStore.isAgentLimited(agent: candidate, model: peerModel) == nil else { return false }
            } catch {
                NSLog("[linkC relay] checkLimitsAndReroute: limit status for %@ — %@", candidate.displayName, String(describing: error))
            }
            if candidate == .claude {
                return FileManager.default.isExecutableFile(atPath: claudePath)
                    || (agentPathResolver?(candidate) ?? AgentDescriptor.resolveExecutable(for: candidate)) != nil
            }
            if let resolver = agentPathResolver { return resolver(candidate) != nil }
            return AgentDescriptor.resolveExecutable(for: candidate) != nil
        }
        // A tiered task can only move to a peer that can actually run its tier. Cursor never
        // resolves one; anyone else with no model configured for it is just as unusable — a
        // "reroute" onto either would only strand the copy in `dispatchTasks` forever.
        if let tier = currentTask?.tier {
            candidates = candidates.filter { resolvedModel(for: $0, tier: tier) != nil }
        }
        candidates.sort { a, b in
            let aActive = store.sessions.contains { $0.cwd == norm && $0.agentKind == a && $0.state != .ended }
            let bActive = store.sessions.contains { $0.cwd == norm && $0.agentKind == b && $0.state != .ended }
            return aActive && !bActive
        }
        // A task on its last hop moves nowhere, so OpenCode/Kilo is not asked about it: the hop-exhausted
        // path below tells its delegator.
        var modelRefusal: (agent: AgentKind, reason: String)?
        while let candidate = candidates.first, candidate == .opencode || candidate == .kilo,
              let currentTask, currentTask.hop < 2 {
            let tier = currentTask.tier ?? defaultTier(for: candidate)
            let availability = candidate == .kilo
                ? kiloModelAvailability(in: norm, tier: tier)
                : openCodeModelAvailability(in: norm, tier: tier)
            switch availability {
            case .checking:
                // Free-model listing is still running off the main actor. Forget this screen's scan
                // so the next tick reads the unchanged screen again from the start; `recordLimit` keeps a
                // live record as it is, so reading it twice records nothing new. The signature is forgotten
                // too, but only when this pass set it, which only a pass with no hold in force does: a pass
                // with one never sets it, so clearing it there would take away the stale-banner guard of
                // the pass that began the hold.
                // The hold in force this pass (cleared above because it ended or the worker went quiet)
                // is put back: the next pass then continues it, meets `limitHoldCap` or a quiet worker
                // at once, and goes on against the listing. Without it a worker still busy would start
                // a fresh hold, and a fresh notice, on every listing, and its task would never move.
                limitScans[sessionId] = nil
                if held == nil { limitSignatures[sessionId] = nil }
                limitHolds[sessionId] = held
                return false
            case .available:
                break
            case .refused(let reason), .uncheckable(let reason):
                candidates.removeFirst()
                modelRefusal = (candidate, reason)
                continue
            }
            break
        }

        let hop = currentTask?.hop ?? 0
        guard hop < 2, let target = candidates.first else {
            if let currentTask, let modelRefusal {
                // Once per limit: the session is held in `.error` from here, so this tick is not repeated.
                announceOpenCodeRefusal(
                    modelRefusal.reason,
                    notice: "\(session.agentKind.displayName) reached its usage limit, and task \(currentTask.shortId) stays with it: \(modelRefusal.agent.displayName) can't take it — \(modelRefusal.reason)",
                    from: session.agentKind, to: currentTask.fromAgent, taskId: currentTask.id, inboxStore: inboxStore)
                stopAtLimit(session)
                return true
            }
            if let currentTask, let tier = currentTask.tier {
                // No peer can serve this tier. Cancelling the task and announcing a reroute
                // would be a lie — nothing was rerouted, and the hop copy could never be
                // delivered — so the task and the delegator stay untouched. The session must
                // still be marked, though: leaving it as it was let the top-of-function guard
                // never trip, so the very next tick re-detected the same banner still sitting
                // in the scrollback and re-recorded the limit, pushing its own cooldown out
                // forever. The session's own rate limit may still clear on its own.
                NSLog("[linkC relay] checkLimitsAndReroute: task %@ tier %@ has no capable peer to reroute to — leaving in place",
                      currentTask.shortId, tier.label)
                stopAtLimit(session)
                return true
            }
            tellDelegator()
            stopAtLimit(session)
            notifications.post(
                title: "linkC: Swarm Rate Limited",
                body: "All candidate agents in \(URL(fileURLWithPath: norm).lastPathComponent) are rate limited or the task has exhausted its reroute hops. Pausing auto-delegation.",
                project: norm
            )
            return true
        }

        // Handoff memo from the task's brief (never from messages).
        let handoffGoal = resolveHandoffGoal(workspacePath: norm, explicit: currentTask?.prompt,
                                             context: currentTask?.context, outputFormat: currentTask?.outputFormat)
        do {
            try HandoffComposer.writeHandoffSync(
                workspacePath: norm,
                sourceAgent: session.agentKind,
                lastGoal: handoffGoal?.goal,
                context: handoffGoal?.context,
                outputFormat: handoffGoal?.outputFormat,
                gitSummary: gitStatusSummary(in: norm),
                recentTerminalOutput: recentOutput
            )
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: write handoff — %@", String(describing: error))
        }

        if let currentTask {
            // What the worker was doing when its task moved goes on the task itself, so a reroute
            // can be explained afterwards.
            var evidence = "\(session.agentKind.displayName) session was \(session.state.rawValue)"
            if let since = screenUnchangedSince(sessionId) {
                evidence += ", screen unchanged for \(Int(max(0, tickNow.timeIntervalSince(since))))s"
            }
            if let holdForTask {
                evidence += ", reroute held for \(Int(max(0, tickNow.timeIntervalSince(holdForTask.since))))s"
            }
            // The copy exists only if the cancel succeeded. If the assignee reached a terminal
            // state between the openTasks read and here, the transition throws and nothing is
            // re-dispatched or announced. A verified copy keeps its verification and the gate it
            // passed, and is not gated again: HEAD has moved and the tree may hold partial work.
            var copyId: String?
            var cancelled = false
            do {
                try inboxStore.cancelTask(
                    taskId: currentTask.id, reason: "rerouted to \(target.displayName) after limit — \(evidence)"
                )
                cancelled = true
                NSLog("[linkC relay] checkLimitsAndReroute: task %@ cancelled, rerouted to %@ (hop %d) — limit rule '%@' matched; %@",
                      currentTask.shortId, target.displayName, hop + 1, match.matchedPattern, evidence)
                tellDelegator()
                copyId = try createRerouteCopy(of: currentTask, to: target, hop: hop + 1, in: inboxStore)
            } catch {
                NSLog("[linkC relay] checkLimitsAndReroute: task %@ cancel/hop %d copy — %@", currentTask.shortId, hop + 1, String(describing: error))
            }
            // The cancelled original says where its work went, so a message addressed to it can name the copy.
            if let copyId {
                do {
                    try inboxStore.markRerouted(taskId: currentTask.id, to: copyId)
                } catch {
                    NSLog("[linkC relay] checkLimitsAndReroute: task %@ rerouted to %@, but could not record the copy on it — %@",
                          currentTask.shortId, String(copyId.prefix(8)), String(describing: error))
                }
            }
            // Whoever sent the task waits on it, whatever kind of agent it is. With no session named, a sender
            // of the limited agent's own kind cannot be told apart from the session that hit the limit.
            if cancelled, currentTask.fromSessionId.map({ $0 != session.id }) ?? (currentTask.fromAgent != session.agentKind) {
                tellDelegatorOfReroute(of: currentTask, from: session, to: target, copyId: copyId, inboxStore: inboxStore)
            }
            // This project's inbox lock is released: the sending project's pointer follows the copy, so
            // its answer still finds the session that asked. Never both locks at once.
            if let copyId, let fromProject = currentTask.fromProject {
                followReroute(from: currentTask, toCopy: copyId, to: target, inProject: fromProject)
            }
        } else {
            // Nothing is in flight, so there is nothing to move. linkC does NOT invent work
            // here. It used to create a "continue from the handoff" task for a peer, so a
            // single false-positive match spent another agent's quota on work nobody asked
            // for. The limit is recorded and the session marked; what to do next is the
            // person's call.
            NSLog("[linkC relay] checkLimitsAndReroute: %@ limited (%@) with nothing in flight; recorded only",
                  session.agentKind.displayName, match.matchedPattern)
        }

        stopAtLimit(session)
        processPendingMessages(workspacePath: norm)
        return true
    }
}

extension AppCoordinator {
    /// The reroute copy of `task` for `target`: the same work from the same place, so it keeps the return
    /// address, the sender's context and output format and, for an ask, stays a question. Returns the
    /// copy's id. Kept out of line: inlined into `checkLimitsAndReroute`, Swift 6.3.3's release optimizer
    /// (CopyPropagation) crashes on it.
    @inline(never)
    fileprivate func createRerouteCopy(of task: TaskRecord, to target: AgentKind, hop: Int,
                                       in inboxStore: InboxStore) throws -> String {
        let effort = Self.rerouteEffort(task.effort, to: target)
        if let asked = task.effort, effort == nil {
            NSLog("[linkC relay] reroute: %@ takes no %@ effort, so task %@'s copy runs at its tier's effort",
                  target.displayName, asked.rawValue, task.shortId)
        }
        return try inboxStore.createTask(
            from: task.fromAgent, to: target, fromSessionId: task.fromSessionId,
            tier: task.tier, effort: effort, prompt: task.prompt,
            files: task.files, hop: hop, force: true,
            verification: task.verification, gate: task.gate,
            fromProject: task.fromProject, isQuestion: task.isQuestion,
            context: task.context, outputFormat: task.outputFormat, worktreePath: task.worktreePath,
            worktreeOf: task.worktreeOf
        ).id
    }

    /// The effort a reroute copy keeps: the task's, when `target` takes that level. One it cannot take
    /// would be refused at launch, so the copy carries none and runs at its tier's configured effort.
    nonisolated static func rerouteEffort(_ effort: ReasoningEffort?, to target: AgentKind) -> ReasoningEffort? {
        guard let effort, AgentEffortSupport.forAgent(target).levels?.contains(effort) == true else { return nil }
        return effort
    }

    /// Points the sending project's record of `task` at its reroute copy, `copyId`. A failure leaves the
    /// record on the cancelled original, so it is logged with both ids.
    fileprivate func followReroute(from task: TaskRecord, toCopy copyId: String, to target: AgentKind, inProject home: String) {
        let copyShortId = String(copyId.prefix(8))
        guard workspaceExists(home) else {
            NSLog("[linkC relay] checkLimitsAndReroute: task %@ rerouted to %@, but its sending project is gone — %@",
                  task.shortId, copyShortId, home)
            return
        }
        do {
            if try InboxStore(workspaceRoot: home).replaceSent(taskId: task.id, with: copyId, toAgent: target) == false {
                NSLog("[linkC relay] checkLimitsAndReroute: task %@ rerouted to %@, but %@ holds no record of having sent it",
                      task.shortId, copyShortId, home)
            }
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: task %@ rerouted to %@, but %@'s record of it could not follow — %@",
                  task.shortId, copyShortId, home, String(describing: error))
        }
    }

    /// Takes out the Claude limits a current status-line reading refutes: one recorded from the screen
    /// (before the reading was taken) that the reading, with no window at its limit, says is not a
    /// limit — an agent quoting another CLI's error, say. Without this a false limit would sit for its
    /// whole cooldown. Looks in `workspaces`, the folders the sweep already watches (live sessions, MCP
    /// servers and the sidebar's projects), so a project whose Claude session has ended is covered. Done
    /// once per reading and set of workspaces, not once a tick; a workspace whose inbox could not be
    /// changed is tried again on the next tick.
    func clearRefutedClaudeLimits(in workspaces: Set<String>) {
        guard let observedAt = claudeUsage?.observedAt,
              ClaudeLimitEvidence.of(claudeUsage, now: now()) == .underLimit else { return }
        guard !workspaces.isEmpty else { return }
        if let swept = claudeLimitSweep, swept.reading == observedAt, swept.workspaces == workspaces { return }
        var failed = false
        for workspace in workspaces {
            do {
                let cleared = try InboxStore(workspaceRoot: workspace)
                    .clearLimits(agent: .claude, recordedBefore: observedAt, timeout: Self.relayLockTimeout)
                for limit in cleared {
                    NSLog("[linkC relay] Claude's limit in %@ ('%@', recorded from the screen) cleared: the status line has no window at its limit",
                          workspace, limit.reason)
                }
            } catch {
                failed = true
                NSLog("[linkC relay] clearing Claude's refuted limit in %@ — %@", workspace, String(describing: error))
            }
        }
        claudeLimitSweep = failed ? nil : (observedAt, workspaces)
    }

    /// Records `session`'s agent as out of quota: until the limit's own reset when there is real
    /// evidence of one, otherwise for the rule's fixed cooldown.
    fileprivate func recordLimit(of session: Session, match: LimitMatch, at tickNow: Date, inboxStore: InboxStore) {
        // The agent's current usage, if any — Claude's freshest number is the live status-line
        // reading; every other agent goes through its own registered reader (empty/production —
        // see `usageReaders`'s doc comment).
        let usage: AgentUsage? = session.agentKind == .claude ? claudeUsage : usageReaders[session.agentKind]?()
        // Whether there is real evidence to rest on (a usage window's own reset, or a time the
        // banner itself states) — not merely `checkLimitsAndReroute`'s fixed fallback duration
        // recomputed against a later `now`, which would always look "later" than an already-live
        // cooldown that is actually ticking down. See `LimitCooldown.hasConfidentSignal`.
        let hasConfidentExpiry = LimitCooldown.hasConfidentSignal(
            bannerText: match.bannerText, usage: usage, now: tickNow, calendar: .current
        )
        let pool = ModelPool.pool(of: session.model ?? "", agent: session.agentKind)
        do {
            try inboxStore.recordLimit(agent: session.agentKind, reason: match.matchedPattern,
                                       cooldown: match.cooldown, pool: pool)
            if hasConfidentExpiry {
                // recordLimit only ever creates the record with the fixed cooldown (or keeps a
                // still-live one exactly as it was); extendLimit is the only thing allowed to push
                // it out further to the more accurate expiry below, and only ever later, never
                // shorter.
                let expiry = LimitCooldown.expiry(
                    bannerText: match.bannerText, usage: usage, now: tickNow, calendar: .current, fallback: match.cooldown
                )
                try inboxStore.extendLimit(agent: session.agentKind, until: expiry, pool: pool)
            }
            // The limit as recorded, which may be one a moment ago that this match only found again.
            if let live = try inboxStore.liveLimits(agent: session.agentKind).first(where: { $0.pool == pool }),
               let event = modLimits.hit(agent: session.agentKind, pool: pool, project: session.cwd, resetsAt: live.cooldownExpiresAt) {
                onModEvent?(event)
            }
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: record limit — %@", String(describing: error))
        }
    }

    /// Leaves `session` in `.error` for the usage limit it hit, and remembers the limit put it there: the
    /// reaper closes such a worker once it holds no open task, as `.error` is otherwise never idle.
    fileprivate func stopAtLimit(_ session: Session) {
        limitedWorkers.insert(session.id)
        stoppedAtLimit.insert(session.id)
        store.updateState(id: session.id, to: .error)
    }

    /// Tells the delegator of `task`, in a line linkC types, that its worker hit a usage limit and where the
    /// work went. The notice `checkLimitsAndReroute` also sends is shown in the inbox and never typed, so an
    /// orchestrator that does not read its inbox would wait on a task that had left. The line is filed under
    /// the copy: a sending project knows the work by that id once its pointer has followed it, and finds the
    /// session that asked by it. `copyId` is nil when the task was cancelled but no copy could be made, which
    /// the line says, so the delegator sends it again. The line quotes no limit banner: an agent that
    /// repeated it would read as limited itself.
    private func tellDelegatorOfReroute(
        of task: TaskRecord, from session: Session, to target: AgentKind, copyId: String?, inboxStore: InboxStore
    ) {
        let worker = session.agentKind.displayName
        var body: String
        if copyId != nil {
            body = "moved: \(worker) reached its usage limit on task \(task.shortId), so linkC gave the work to \(target.displayName) under this id. Its result comes back to you as usual, so there is nothing to do."
        } else {
            body = "stopped: \(worker) reached its usage limit. linkC could not move the work to another agent, so nothing is running it: delegate it again."
        }
        if session.isWorker { body += " The \(worker) worker closes by itself." }
        typeToDelegator(of: task, filedUnder: copyId ?? task.id, body, inboxStore: inboxStore)
    }

    /// Tells whoever sent `session` more to do after its last task had ended that the limit stopped it. No task is
    /// open for it, so nothing else would, and the sender would wait for an answer.
    private func tellOfLimitedFollowUp(_ session: Session, inboxStore: InboxStore) {
        do {
            let inbox = try inboxStore.load(timeout: Self.relayLockTimeout)
            guard let task = inbox.tasks.last(where: { $0.assigneeSessionId == session.id }),
                  inbox.messages.contains(where: { $0.isFollowUp(to: task) }) else { return }
            let worker = session.agentKind.displayName
            let end = inbox.liveLimit(for: session.agentKind).map { " until \(MCPServer.limitEndText($0.cooldownExpiresAt))" } ?? ""
            typeToDelegator(
                of: task, filedUnder: task.id,
                "stopped: \(worker) reached its usage limit\(end), on what you sent it after this task ended. No other agent has that work: do it yourself or delegate it again.",
                inboxStore: inboxStore)
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: session %@, whether a follow-up was under way — %@", session.id, String(describing: error))
        }
    }

    /// Queues `body` as a line linkC types to the delegator of `task`; one the inbox cannot take now goes out with
    /// `sendPendingDelegatorNotices`.
    private func typeToDelegator(of task: TaskRecord, filedUnder taskId: String, _ body: String, inboxStore: InboxStore) {
        do {
            try inboxStore.tellDelegator(taskId: taskId, body: body, timeout: Self.relayLockTimeout)
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: task %@ line to its delegator, to be tried again — %@", task.shortId, String(describing: error))
            pendingDelegatorNotices.append(PendingDelegatorNotice(
                workspace: ProjectPath.canonical(inboxStore.workspaceRoot), sender: task.toAgent, delegator: task.fromAgent,
                taskId: taskId, body: body, isTyped: true))
        }
    }

    /// The model a task would run: its own model, or its tier's configured model.
    func modelForLimit(of task: TaskRecord) -> String? {
        if let model = task.model { return model }
        if let tier = task.tier { return resolvedModel(for: task.toAgent, tier: tier) }
        return nil
    }

    /// A limit rule matched the screen of a session that is busy with `task`. True while the
    /// reroute stays held back: the task is left where it is. `previous` is the hold already in
    /// place for this task (nil for one that begins now). False once `limitHoldCap` has passed
    /// since it began: the task moves anyway. `busy` says why the session counts as busy.
    ///
    /// The delegator is told once the hold has outlasted two quiet periods. A worker whose turn has
    /// ended is moved within one quiet period and a tick, and a notice that the task was left with
    /// it would be contradicted by that move.
    fileprivate func holdBack(
        _ match: LimitMatch, task: TaskRecord, of session: Session, busy: String,
        since previous: LimitHold?, at tickNow: Date, inboxStore: InboxStore
    ) -> Bool {
        var hold = previous ?? LimitHold(taskId: task.id, since: tickNow)
        let heldFor = tickNow.timeIntervalSince(hold.since)
        guard heldFor < Self.limitHoldCap else {
            NSLog("[linkC relay] checkLimitsAndReroute: %@ (session %@) is still busy — %@ — %ds after its limit rule '%@' matched; task %@ moves anyway",
                  session.agentKind.displayName, session.id, busy, Int(heldFor), match.matchedPattern, task.shortId)
            return false
        }
        if previous == nil {
            NSLog("[linkC relay] checkLimitsAndReroute: %@ matched limit rule '%@' but %@ (session %@); task %@ left in place for up to %ds",
                  session.agentKind.displayName, match.matchedPattern, busy, session.id, task.shortId, Int(Self.limitHoldCap))
        }
        if !hold.delegatorTold, heldFor >= 2 * turnEndQuietPeriod {
            hold.delegatorTold = true
            tellDelegatorOfHold(task: task, of: session, busy: busy, inboxStore: inboxStore)
        }
        limitHolds[session.id] = hold
        return true
    }

    /// The rule that keeps `task` with `session` through a usage limit, as its delegator is told it; nil for a
    /// task that moves to another agent.
    private static func staysAtLimit(_ task: TaskRecord, with session: Session) -> String? {
        if task.model != nil { return "A task with a model is never moved to another agent" }
        return task.isForManager || session.leads(task) ? "A manager's task is never moved to another agent" : nil
    }

    /// Tells the delegator of a task that it stays with its limited session, and by which `rule`.
    private func tellDelegatorTaskStays(_ task: TaskRecord, because rule: String, of session: Session, inboxStore: InboxStore) {
        let model = task.model ?? session.model
        var why = "\(session.agentKind.displayName) reached its usage limit\(model.map { " on model \($0)" } ?? "")."
        do {
            if let limit = try inboxStore.isAgentLimited(agent: session.agentKind, model: model, timeout: Self.relayLockTimeout) {
                why += try " " + MCPServer.limitRefusal(
                    agent: session.agentKind, limit: limit, model: model, readLists: modelLists,
                    settings: liveModelSettings(), inboxStore: inboxStore, lockTimeout: Self.relayLockTimeout)
            }
        } catch {
            NSLog("[linkC relay] task %@ — limit status for its notice — %@", task.shortId, String(describing: error))
        }
        NSLog("[linkC relay] checkLimitsAndReroute: task %@ stays — %@ — %@", task.shortId, rule, why)
        notifications.post(title: "linkC: \(session.agentKind.displayName) Rate Limited", body: why, project: session.cwd)
        guard task.fromAgent != session.agentKind else { return }
        sendDelegatorNotice(
            "Task \(task.shortId) stays with \(session.agentKind.displayName): \(why) \(rule); it carries on when the limit ends. linkc_cancel_task(\"\(task.id)\") to stop it.",
            from: session.agentKind, to: task.fromAgent, taskId: task.id, inboxStore: inboxStore)
    }

    /// Sends `body` to `delegator`; when the inbox cannot take it now, it is kept and sent again on
    /// each relay tick of its workspace until it is written.
    private func sendDelegatorNotice(
        _ body: String, from sender: AgentKind, to delegator: AgentKind, taskId: String?, inboxStore: InboxStore
    ) {
        guard !enqueueDelegatorNotice(body, from: sender, to: delegator, taskId: taskId, inboxStore: inboxStore) else { return }
        pendingDelegatorNotices.append(PendingDelegatorNotice(
            workspace: ProjectPath.canonical(inboxStore.workspaceRoot), sender: sender, delegator: delegator,
            taskId: taskId, body: body))
    }

    /// Sends again the notices of `workspacePath` the inbox could not take. Returns `true` when the
    /// inbox lock was still contended after `Self.relayLockTimeout`, so the tick stops there. A notice
    /// that fails for any other reason stays, and the failure is logged on every try.
    @discardableResult
    func sendPendingDelegatorNotices(workspacePath: String, inboxStore: InboxStore) -> Bool {
        let norm = ProjectPath.canonical(workspacePath)
        guard workspaceExists(norm) else { return false }
        for notice in pendingDelegatorNotices where notice.workspace == norm {
            do {
                if notice.isTyped, let taskId = notice.taskId {
                    try inboxStore.tellDelegator(taskId: taskId, body: notice.body, timeout: Self.relayLockTimeout)
                } else {
                    _ = try inboxStore.enqueue(
                        from: notice.sender, to: notice.delegator, kind: .notice, taskId: notice.taskId, body: notice.body,
                        timeout: Self.relayLockTimeout)
                }
            } catch {
                if isRelayLockTimeout(error) { return true }
                NSLog("[linkC relay] notice to the delegator, tried again — %@", String(describing: error))
                continue
            }
            if let sent = pendingDelegatorNotices.firstIndex(of: notice) { pendingDelegatorNotices.remove(at: sent) }
        }
        return false
    }

    /// Tells a worker whose task stayed with it through a limit that the limit has ended, once
    /// its session is out of `.error`. Nothing else would: the task is still started, and the worker
    /// is idle at its prompt with no one asking it to go on. A notice that cannot be written is tried
    /// again on the next sample, since the entry stays until it is. A task that has ended meanwhile, or
    /// moved to another worker, needs no word.
    func resumeTaskAfterLimit(of sessionId: String) {
        guard let taskId = limitHeldTasks[sessionId],
              let session = store.session(id: sessionId), session.state != .error, session.state != .ended else { return }
        let inbox = InboxStore(workspaceRoot: session.cwd)
        do {
            // A restart also takes the session out of `.error`, whether or not the limit has ended.
            guard try inbox.isAgentLimited(agent: session.agentKind, model: session.model, timeout: Self.relayLockTimeout) == nil else { return }
            let task = try inbox.task(id: taskId, timeout: Self.relayLockTimeout)
            if let task, task.assigneeSessionId == sessionId, task.state == .delivered || task.state == .started {
                _ = try inbox.enqueue(
                    from: session.agentKind, to: session.agentKind, kind: .command, toSessionId: sessionId,
                    body: "linkC: the limit has ended. Carry on with task \(task.id).", timeout: Self.relayLockTimeout)
            }
            limitHeldTasks[sessionId] = nil
        } catch {
            NSLog("[linkC relay] resumeTaskAfterLimit: session %@ task %@ — %@ (trying again next sample)",
                  sessionId, taskId, String(describing: error))
        }
    }

    private func tellDelegatorOfHold(task: TaskRecord, of session: Session, busy: String, inboxStore: InboxStore) {
        guard task.fromAgent != session.agentKind else { return }
        let outcome = Self.staysAtLimit(task, with: session).map { "\($0), so it stays with this one." }
            ?? "It moves to another agent once the worker is quiet, or at most \(Int(Self.limitHoldCap / 60)) minutes after the limit rule first matched."
        do {
            _ = try inboxStore.enqueue(
                from: session.agentKind, to: task.fromAgent, kind: .notice, taskId: task.id,
                body: "\(session.agentKind.displayName)'s screen matches a limit rule but \(busy), so task \(task.shortId) is left with it for now. \(outcome) linkc_cancel_task(\"\(task.id)\") to stop it now."
            )
        } catch {
            NSLog("[linkC relay] checkLimitsAndReroute: task %@ held-back notice — %@", task.shortId, String(describing: error))
        }
    }
}

/// A reroute held back for a busy worker: the task it is for, when the hold began, and whether the
/// delegator has been told.
struct LimitHold: Equatable {
    let taskId: String
    let since: Date
    var delegatorTold = false
}

/// The run `launchVerifications` starts: the gate at base, or verification at the reported sha.
private enum VerificationRun: Sendable {
    case gate(Verification)
    case verify(Verification, sha: String)
}

/// Everything the limit rules' answer depends on for one session: the screen (by
/// `ScreenSnapshot.fingerprint`), the agent whose rules apply, what linkC has typed into the
/// session, whose echo the rules leave out, and whether Claude's status line shows a spent window.
struct LimitScan: Equatable {
    let screen: Int
    let agent: AgentKind
    let injected: [String]
    let windowSpent: Bool
}

/// The wait for a repository that stands in front of a workspace's next verification.
struct VerificationWaiter {
    let id: UUID
    let taskId: String
    /// The background attempt; cancelling it ends the wait.
    let attempt: Task<Void, Never>
    /// Whether a look has found the repository held. Until then the wait is only starting: a free repository is
    /// taken at the first look.
    var looked = false
    /// Who held the repository the last time the lock file named one, for a person; nil until it did.
    var heldBy: String?

    init(id: UUID, taskId: String, attempt: Task<Void, Never>) {
        self.id = id
        self.taskId = taskId
        self.attempt = attempt
    }
}
