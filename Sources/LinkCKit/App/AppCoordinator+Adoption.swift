import Foundation

/// An agent the user starts in one of linkC's terminals is a session while it runs, so the linkC MCP can list
/// it, message it and turn on Remote Control in it. The session takes the terminal's id, so the terminal, the
/// relay's typing and the agent's own MCP calls (`LINKC_SESSION`) all find it. It is never started, never
/// remembered for a restore, and never handed a task nobody addressed to it. When the agent ends it goes, and
/// the terminal stays a plain one.
extension AppCoordinator {
    /// How many ticks in a row a running terminal must show no agent before its session goes: one missed
    /// sample would otherwise end it, and a message addressed to its id in that window would fail as sent
    /// to a worker that ended.
    static let adoptionMissesBeforeDrop = 2

    /// How long an adopted Claude may go without a status file before linkC says so.
    static let claudeStatusWait: TimeInterval = 30

    /// The start of every pass: where each terminal's shell is and which agent runs in it, then what that
    /// calls for. Sampling is cheap and the panel's own pass repeats it, with the same result.
    func sampleAdoptedTerminals() {
        guard let shells else { return }
        shells.sampleDirectories()
        shells.sampleAgents()
        reconcileAdoptedTerminals()
    }

    /// Adopts the terminals that now run an agent, follows an adopted terminal to another agent, drops the
    /// sessions whose terminal runs no agent anymore, and reads what each adopted Claude reports doing.
    func reconcileAdoptedTerminals() {
        guard let shells else { return }
        let rows = shells.store.rows
        let plan = TerminalAdoption.reconcile(shells: rows, sessions: store.sessions)
        for adoption in plan.adopt { adopt(adoption) }
        for retype in plan.retype {
            // A new agent has none of the last one's injections, limit holds, watches or paste readiness.
            if let ended = store.session(id: retype.id) {
                takeAgentOffBoard(of: ended.id, in: ended.cwd)
                failWorkBound(toTheAgentOf: ended)
                failRemoteControlRun(of: ended, because: RemoteControl.agentChanged)
            }
            store.retypeAdopted(id: retype.id, to: retype.agent)
            // The user's last key is the terminal's, not the agent's.
            let lastKey = remoteControl.lastUserInput[retype.id]
            forgetState(of: retype.id)
            remoteControl.lastUserInput[retype.id] = lastKey
            terminals.session(id: retype.id)?.restartPasteSettle()
            if retype.agent == .claude { adoptedStatusWaiting[retype.id] = now() }
        }
        let dropping = Set(plan.drop)
        for id in adoptionMisses.keys where !dropping.contains(id) { adoptionMisses.removeValue(forKey: id) }
        for id in plan.drop {
            // A shell that is still running is only missing its agent for now; one that exited or is gone has
            // nothing left to miss.
            if rows.first(where: { $0.id == id })?.state == .running {
                let misses = (adoptionMisses[id] ?? 0) + 1
                adoptionMisses[id] = misses
                guard misses >= Self.adoptionMissesBeforeDrop else { continue }
            }
            unadopt(sessionId: id)
        }
        applyAdoptedClaudeStates(rows)
    }

    /// Whether `session`'s agent runs in its terminal right now, for whatever is about to be typed into it (what
    /// `purpose` names, for the log). An adopted session outlives its agent by up to `adoptionMissesBeforeDrop`
    /// ticks, idle, and a shell has bracketed paste on: text typed then is pasted and run as a command. So the
    /// row's last sample is not enough; this looks at the terminal itself. A session linkC launched is its
    /// agent's own process and always passes. An agent of another kind than the session's does not: what was
    /// meant for the one is not for the other.
    func agentRunsInTerminal(_ session: Session, purpose: String) -> Bool {
        guard session.adoptedTerminal else { return true }
        guard let terminal = terminals.session(id: session.id) else {
            NSLog("[linkC] %@ was not typed into %@: its terminal is gone", purpose, session.id)
            return false
        }
        let running = terminal.sampleForegroundAgent(fresh: true)
        guard running == session.agentKind else {
            NSLog("[linkC] %@ was not typed into %@: the %@ in that terminal is no longer running (the terminal shows %@)",
                  purpose, session.id, session.agentKind.displayName, running.displayName)
            return false
        }
        // An agent stopped with Ctrl-Z, or sent to the background, is still in the process tree, but the shell has
        // the terminal back: it would take what is typed.
        guard terminal.agentHoldsTerminal(kind: session.agentKind) else {
            NSLog("[linkC] %@ was not typed into %@: the %@ in that terminal is stopped or in the background",
                  purpose, session.id, session.agentKind.displayName)
            return false
        }
        return true
    }

    /// Whether the user is at an adopted session's terminal: they pressed a key there within
    /// `RemoteControl.userQuiet`, or text they typed sits unsent in the agent's prompt (the dim example an empty
    /// prompt shows is the agent's own). What the relay would type then lands in their draft, so it stays queued.
    /// Only an adopted session is asked: its terminal is the user's own.
    func userIsAtTerminal(of session: Session) -> Bool {
        guard session.adoptedTerminal, let terminal = terminals.session(id: session.id) else { return false }
        if let lastKey = remoteControl.lastUserInput[session.id], now().timeIntervalSince(lastKey) < RemoteControl.userQuiet {
            return true
        }
        return RemoteControlScreen.input(in: terminal.screenSnapshot().rows, plainRows: terminal.plainRows) == .text
    }

    /// The process of the agent running in an adopted session's terminal, the one it is listed by on the
    /// blackboard; nil when none of its kind runs there now. The process found last time is kept while it is
    /// still that agent, so the tree is walked only when the agent changed.
    func adoptedAgentPid(of session: Session, in terminal: TerminalSession) -> pid_t? {
        if let known = adoptedAgentPids[session.id], ProcessSnooper.detectAgent(ofProcess: known) == session.agentKind {
            return known
        }
        guard let found = ProcessSnooper.detectAgentProcess(inProcessTreeOf: terminal.processId),
              found.agent == session.agentKind else {
            takeAgentOffBoard(of: session.id, in: session.cwd)
            return nil
        }
        // A swap leaves the last agent's record behind unless it goes now.
        if adoptedAgentPids[session.id] != found.pid { takeAgentOffBoard(of: session.id, in: session.cwd) }
        adoptedAgentPids[session.id] = found.pid
        return found.pid
    }

    /// Forgets the agent process kept for `sessionId` and takes its record off the blackboard of `workspacePath`:
    /// the agent ended or was swapped, and the record would stay until it went stale.
    private func takeAgentOffBoard(of sessionId: String, in workspacePath: String) {
        guard let pid = adoptedAgentPids.removeValue(forKey: sessionId) else { return }
        do {
            try BlackboardStore(workspaceRoot: workspacePath).removeAgent(pid: pid, timeout: 0.5)
        } catch {
            NSLog("[linkC] terminal adoption: could not take the agent of %@ (pid %d) off the board — %@",
                  sessionId, pid, String(describing: error))
        }
    }

    /// The session's id is its terminal's, so the next agent started there has it too: what was addressed to
    /// the agent that ended through the id would reach that one. It fails now, as an ended worker's does: the
    /// tasks pinned to it and the tasks it held, then the messages to it (and those about a task it
    /// delegated, which go to their delegator by id). A task it delegated carries on, but its delegator is
    /// gone: nothing about it goes to a session as such (`orphanedDelegations`). Notices are never typed, so
    /// none is touched.
    func failWorkBound(toTheAgentOf session: Session, in store: InboxStore? = nil) {
        let inbox = store ?? InboxStore(workspaceRoot: session.cwd)
        let timeout = Self.relayLockTimeout
        let reason = "the agent in that terminal ended"
        do {
            let open = try inbox.openTasks(timeout: timeout)
            // Marked before anything is changed: a call that fails below must not leave a task this agent delegated
            // with a delegator that the next agent started here could take for its own.
            var orphaned = orphanedDelegations[session.cwd] ?? []
            orphaned.formUnion(open.filter { $0.fromSessionId == session.id }.map(\.id))
            orphanedDelegations[session.cwd] = orphaned
            for task in open {
                switch task.state {
                case .queued where task.targetSessionId == session.id:
                    try inbox.expireTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "expired — \(reason)", timeout: timeout)
                    logTaskEnded(task, as: "expired", reason: reason)
                case .delivered where task.assigneeSessionId == session.id, .started where task.assigneeSessionId == session.id:
                    try inbox.failTaskAndNotify(
                        taskId: task.id, reason: reason, notifyBody: "failed — \(reason)", timeout: timeout)
                    logTaskEnded(task, as: "failed", reason: reason)
                default:
                    break
                }
            }
            let pending = try inbox.fetchPending(timeout: timeout)
            for message in pending where message.kind != .notice {
                guard try isBound(message, to: session.id, in: inbox) else { continue }
                try inbox.markMessageFailed(id: message.id, timeout: timeout)
                NSLog("[linkC relay] message %@ failed — %@ (%@ session %@)",
                      message.id, reason, session.agentKind.displayName, session.id)
                notifications.post(
                    title: "linkC: a message was not delivered",
                    body: "It was for the \(session.agentKind.displayName) in a terminal, and \(reason) before it could be delivered.",
                    project: session.cwd)
            }
            // Only a task that is open or still has a message waiting can have a delegator to find.
            let live = Set(open.map(\.id)).union(pending.compactMap(\.taskId))
            orphanedDelegations[session.cwd] = orphaned.intersection(live)
            if orphanedDelegations[session.cwd]?.isEmpty == true { orphanedDelegations.removeValue(forKey: session.cwd) }
        } catch {
            NSLog("[linkC] terminal adoption: what was addressed to the %@ in %@ could not be failed, and may reach the next agent started there — %@",
                  session.agentKind.displayName, session.id, String(describing: error))
        }
    }

    /// Whether `message` goes to the session `id` and no other: addressed to it, or about a task it delegated.
    private func isBound(_ message: PendingMessage, to id: String, in inbox: InboxStore) throws -> Bool {
        if let addressee = message.toSessionId { return addressee == id }
        guard let taskId = message.taskId else { return false }
        let timeout = Self.relayLockTimeout
        if let record = try inbox.task(id: taskId, timeout: timeout) { return record.fromSessionId == id }
        return try inbox.sentTask(matching: taskId, timeout: timeout)?.fromSessionId == id
    }

    /// The user pressed a key in a terminal: Remote Control keeps off an adopted session's terminal until they
    /// stop, as it does off one linkC launched.
    func userTyped(inTerminal id: String) {
        guard store.session(id: id)?.adoptedTerminal == true else { return }
        remoteControl.lastUserInput[id] = now()
    }

    /// A shell's exit: its adopted session, if it has one, goes before the row reads as exited.
    func shellExited(_ id: String) {
        guard store.session(id: id)?.adoptedTerminal == true else { return }
        unadopt(sessionId: id)
    }

    /// Ends an adopted session without touching its terminal, the manifest or any settings file: the session
    /// and everything the coordinator kept for it go, and the terminal carries on as a plain one.
    func unadopt(sessionId: String) {
        let ended = store.session(id: sessionId)
        guard store.removeAdopted(id: sessionId) else {
            NSLog("[linkC] terminal adoption: %@ is not an adopted session, so none was dropped", sessionId)
            return
        }
        adoptionMisses.removeValue(forKey: sessionId)
        if let ended {
            takeAgentOffBoard(of: sessionId, in: ended.cwd)
            failWorkBound(toTheAgentOf: ended)
            failRemoteControlRun(of: ended, because: RemoteControl.agentExited)
        }
        forgetState(of: sessionId)
        NSLog("[linkC] terminal adoption: %@ runs no agent anymore; its session was dropped and its terminal kept", sessionId)
    }

    /// Ends the Remote Control run of an agent that left its session's terminal, and tells the user. Its command
    /// was for that agent: the session's id comes back when the next agent starts there, and it must not be typed
    /// into that one.
    private func failRemoteControlRun(of session: Session, because reason: String) {
        guard var run = remoteControl.runs[session.id], run.outcome == nil else { return }
        run.fail(reason)
        remoteControl.runs[session.id] = run
        reportFailure(of: run, in: session)
    }

    private func adopt(_ adoption: TerminalAdoption.Adoption) {
        store.create(cwd: adoption.cwd, title: adoption.title, id: adoption.id,
                     agentKind: adoption.agent, adoptedTerminal: true)
        terminals.session(id: adoption.id)?.restartPasteSettle()
        if adoption.agent == .claude { adoptedStatusWaiting[adoption.id] = now() }
        NSLog("[linkC] terminal adoption: %@ runs %@; adopted as a session", adoption.id, adoption.agent.displayName)
    }

    /// Says once, when an adopted Claude has shown no status `claudeStatusWait` after it was adopted. linkC
    /// reads `~/.claude/sessions`, and Claude keeps its status under `CLAUDE_CONFIG_DIR` when that is set (and
    /// a Claude old enough keeps none): without it the session stays in its first state whatever Claude does.
    private func noteMissingClaudeStatus(of sessionId: String, row: ShellRow) {
        guard let since = adoptedStatusWaiting[sessionId] else { return }
        if row.agentActivity != nil {
            adoptedStatusWaiting.removeValue(forKey: sessionId)
            return
        }
        guard now().timeIntervalSince(since) >= Self.claudeStatusWait else { return }
        adoptedStatusWaiting.removeValue(forKey: sessionId)
        adoptionWarning(
            "the Claude in terminal \(sessionId) has reported no status in \(Int(Self.claudeStatusWait))s, so its session cannot say what it is doing. "
            + "linkC reads ~/.claude/sessions; if Claude runs with CLAUDE_CONFIG_DIR set it keeps its status elsewhere.")
    }

    /// A Claude the user started by hand has no linkC hooks, so its state is what it reports in its own status
    /// file (`ClaudeActivityReader`, read with the terminal's sample). Entering a state that needs the user
    /// notifies as a launched session does, and ending a turn tells the delegator of a task pinned to it.
    private func applyAdoptedClaudeStates(_ rows: [ShellRow]) {
        for session in store.sessions where session.adoptedTerminal && session.agentKind == .claude {
            guard let row = rows.first(where: { $0.id == session.id }) else { continue }
            noteMissingClaudeStatus(of: session.id, row: row)
            let next = AdoptedClaudeState.state(for: row.agentActivity, current: session.state)
            guard next != session.state else { continue }
            store.updateState(id: session.id, to: next)
            guard let updated = store.session(id: session.id) else { continue }
            if next == .finished {
                relayTurnEnd(sessionId: session.id, workspacePath: session.cwd)
            }
            guard next == .finished || next == .waitingPermission else { continue }
            if FocusPolicy.shouldNotify(
                session: updated, enteredNotifiable: true, isWatchingThisSession: isWatching(session.id)
            ) {
                notifications.post(session: updated)
            }
        }
    }
}
