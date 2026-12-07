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
            store.updateAgentKind(id: retype.id, to: retype.agent)
            forgetState(of: retype.id)
            terminals.session(id: retype.id)?.restartPasteSettle()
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
        return true
    }

    /// A shell's exit: its adopted session, if it has one, goes before the row reads as exited.
    func shellExited(_ id: String) {
        guard store.session(id: id)?.adoptedTerminal == true else { return }
        unadopt(sessionId: id)
    }

    /// Ends an adopted session without touching its terminal, the manifest or any settings file: the session
    /// and everything the coordinator kept for it go, and the terminal carries on as a plain one.
    func unadopt(sessionId: String) {
        guard store.removeAdopted(id: sessionId) else {
            NSLog("[linkC] terminal adoption: %@ is not an adopted session, so none was dropped", sessionId)
            return
        }
        adoptionMisses.removeValue(forKey: sessionId)
        forgetState(of: sessionId)
        NSLog("[linkC] terminal adoption: %@ runs no agent anymore; its session was dropped and its terminal kept", sessionId)
    }

    private func adopt(_ adoption: TerminalAdoption.Adoption) {
        store.create(cwd: adoption.cwd, title: adoption.title, id: adoption.id,
                     agentKind: adoption.agent, adoptedTerminal: true)
        terminals.session(id: adoption.id)?.restartPasteSettle()
        NSLog("[linkC] terminal adoption: %@ runs %@; adopted as a session", adoption.id, adoption.agent.displayName)
    }

    /// A Claude the user started by hand has no linkC hooks, so its state is what it reports in its own status
    /// file (`ClaudeActivityReader`, read with the terminal's sample). Entering a state that needs the user
    /// notifies as a launched session does, and ending a turn tells the delegator of a task pinned to it.
    private func applyAdoptedClaudeStates(_ rows: [ShellRow]) {
        for session in store.sessions where session.adoptedTerminal && session.agentKind == .claude {
            guard let row = rows.first(where: { $0.id == session.id }) else { continue }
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
