import Foundation

/// Stops a session's agent and starts it again on the same conversation, so a change of settings, plugins, hooks or
/// the CLI itself reaches it. The session stays the one it was: its id, row, labels, project and tasks. Only the
/// process, its terminal and what was read off its screen are new.
extension AppCoordinator {
    /// Whether the session can be restarted now, for its menu.
    public func restartState(of sessionId: String) -> SessionRestart {
        guard let session = store.session(id: sessionId), let terminal = terminals.session(id: sessionId) else {
            return .unavailable("the session has ended")
        }
        return SessionRestart.decide(
            session, among: store.sessions, launchedAs: terminal.initialAgentKind,
            isRestarting: restarting.contains(sessionId),
            conversationSaved: transcriptPaths[sessionId].map { FileManager.default.fileExists(atPath: $0) } ?? true,
            runningSubagents: usageTracker?.runningSubagents(sessionId, now: now()) ?? 0,
            justTyped: !injectionGapElapsed(sessionId: sessionId))
    }

    /// Restarts the session's agent. `interrupting` says the user agreed to cut off what it is doing; without that a
    /// busy session is refused. Everything that can be refused is refused before the running process is touched, so
    /// an error then leaves the session as it was. An error after it has stopped ends the session as a failed launch
    /// does. Returns once the new process has started, or the user closed the session meanwhile.
    public func restart(sessionId: String, interrupting: Bool = false) async throws {
        learnDshSession(sessionId)
        let state = restartState(of: sessionId)
        guard let session = store.session(id: sessionId), let terminal = terminals.session(id: sessionId) else {
            throw LinkCError.process("Can't restart: the session has ended")
        }
        let interruption: SessionRestart.Interruption?
        switch state {
        case .available:
            interruption = nil
        case .interrupts(let what):
            guard interrupting else { throw LinkCError.process("\(session.title) was not restarted: \(what.reason)") }
            interruption = what
        case .unavailable(let reason):
            throw LinkCError.process("Can't restart \(session.title): \(reason)")
        case .notOffered:
            throw LinkCError.process("Can't restart \(session.title): linkC did not start an agent in it")
        }

        let plan = try planRestart(of: session)
        let command = try launchCommand(for: session, cwd: session.cwd, plan: plan)
        try TerminalSession.checkCanStart(executable: command.executable, cwd: session.cwd)

        restarting.insert(sessionId)
        defer { restarting.remove(sessionId) }
        launches.begin(command.launchId, of: sessionId)
        store.updateState(id: sessionId, to: .starting)
        // One process at a time on a conversation: the new one starts once the old one is gone.
        await exit(of: terminal)
        // Closed while its agent was stopping: there is nothing to bring back.
        guard store.session(id: sessionId) != nil else { return }

        failRemoteControlRun(of: session, because: RemoteControl.sessionRestarted)
        forgetProcessState(of: sessionId)
        usageTracker?.sweepAgents(sessionId, at: now())
        do {
            let fresh = try terminals.replaceSession(sessionId)
            wire(fresh, to: session)
            try start(command, in: fresh, of: sessionId)
        } catch {
            cleanup(sessionId: sessionId, end: .launchFailed)
            throw error
        }
        store.markRestarted(id: sessionId, model: plan.model)
        redrawn.insert(sessionId)
        if interruption != nil { askToCarryOn(session) }
        sweepTicker?.wake()
    }

    /// What the new process opens: the conversation the session has open, on the model and effort it was opened with.
    private func planRestart(of session: Session) throws -> LaunchPlan {
        let agent = session.agentKind
        let conversationId = RelaunchPlan.reopensById.contains(agent) ? session.claudeSessionId : nil
        // OpenCode reopens a conversation on the conversation's own model, whatever it is told.
        let plan = try planLaunch(
            cwd: session.cwd, agent: agent, mode: .continueLast, resumeId: conversationId, tier: nil,
            model: agent == .opencode ? nil : session.model, effort: session.effort)
        guard plan.conversationId == conversationId else {
            throw LinkCError.process("Can't restart \(session.title): "
                + (plan.openCode?.notice ?? "\(agent.shortName) has not saved its conversation"))
        }
        return plan
    }

    /// Stops `terminal`'s process and waits for it to be gone. Its exit is this wait's to hear, not the session's end.
    private func exit(of terminal: TerminalSession) async {
        await withCheckedContinuation { continuation in
            terminal.onTerminated = { _ in continuation.resume() }
            terminal.terminate()
        }
    }

    /// The restart cut a turn off, and the agent comes back idle: with a task still open, nobody else would ask it
    /// to go on. A task a limit holds is left to `resumeModelTaskAfterLimit`.
    private func askToCarryOn(_ session: Session) {
        let inbox = InboxStore(workspaceRoot: session.cwd)
        do {
            for task in try inbox.openTasks(for: session.agentKind)
            where task.assigneeSessionId == session.id && (task.state == .delivered || task.state == .started)
                && limitHeldModelTasks[session.id] != task.id {
                _ = try inbox.enqueue(
                    from: session.agentKind, to: session.agentKind, kind: .command, toSessionId: session.id,
                    body: "linkC: your session was restarted. Carry on with task \(task.id).")
            }
        } catch {
            NSLog("[linkC] restart: %@ could not be asked to carry on with its task — %@", session.title, String(describing: error))
            notifications.post(
                title: "linkC: \(session.title) was not told to carry on",
                body: "It was restarted in the middle of a task, and the message to go on could not be written. Tell it yourself.",
                project: session.cwd)
        }
    }
}
